import XCTest
@testable import NexusCore

/// Vocabulaire de test : famille « cup » (tasse, mug, verre à shot), bouteille, deux objets de bureau sans parent.
private enum KitchenVocab {
    static let entries: [VocabularyEntry] = [
        VocabularyEntry(id: "cup", fr: "tasse", frArticle: "une tasse", en: ["cup"], category: "Cuisine et vaisselle",
                        usage: "Sert à boire.", coco: "cup"),
        VocabularyEntry(id: "mug", fr: "mug", frArticle: "un mug", en: ["mug"], category: "Cuisine et vaisselle",
                        usage: "Boissons chaudes.", coco: "cup"),
        VocabularyEntry(id: "shot_glass", fr: "verre à shot", frArticle: "un verre à shot", en: ["shot glass"],
                        category: "Cuisine et vaisselle", usage: "Petit verre.", coco: "cup"),
        VocabularyEntry(id: "bottle", fr: "bouteille", frArticle: "une bouteille", en: ["bottle"],
                        category: "Cuisine et vaisselle", usage: "Contient un liquide.", coco: "bottle"),
        VocabularyEntry(id: "stapler", fr: "agrafeuse", frArticle: "une agrafeuse", en: ["stapler"],
                        category: "Bureau et papeterie", usage: "Agrafe."),
        VocabularyEntry(id: "tape_dispenser", fr: "dévidoir", frArticle: "un dévidoir", en: ["tape dispenser"],
                        category: "Bureau et papeterie", usage: "Ruban adhésif."),
    ]

    static func classifier(temperature: Double = 10, bias: [Float]? = nil) -> OpenVocabClassifier {
        var rows: [[Float]] = []
        for i in 0..<entries.count {
            var r = [Float](repeating: 0, count: entries.count)
            r[i] = 1
            rows.append(r)
        }
        var config = OpenVocabConfig()
        config.temperature = temperature
        return OpenVocabClassifier(vocabulary: Vocabulary(entries: entries), text: EmbeddingMatrix(rowVectors: rows),
                                   config: config, rowBias: bias)
    }

    static func cup(_ score: Double) -> Detection {
        Detection(classIndex: COCO.index(of: "cup") ?? 41, label: "cup", score: score,
                  box: NRect(x: 0.4, y: 0.4, width: 0.2, height: 0.2))
    }
}

/// Vue fabriquée à la main (entrées « Cuisine et vaisselle » sans parent sauf indication).
private func makeView(_ entries: [(String, Double)], weight: Double = 1, families: [(String, String, Double)] = [],
                      categories: [String: Double] = [:], taught: [(String, Double)] = []) -> RecognitionView {
    var v = RecognitionView(weight: weight)
    v.entries = entries.map { ObjectGuess(id: $0.0, name: $0.0, article: $0.0, category: "Cuisine et vaisselle",
                                          usage: nil, score: $0.1, similarity: 0, source: .vocabulary) }
    v.families = families.map { ObjectGuess(id: $0.0, name: $0.1, article: $0.1, category: "Cuisine et vaisselle",
                                            usage: nil, score: $0.2, similarity: 0, source: .vocabulary, parent: $0.0) }
    v.categories = categories
    v.taught = taught.map { ObjectGuess(id: "taught:" + $0.0, name: $0.0, article: $0.0, category: "Objet appris",
                                        usage: nil, score: $0.1, similarity: 0.9, source: .taught) }
    return v
}

final class RecognitionFusionTests: XCTestCase {

    func testVeryConfidentDetectorExcludesOtherCOCOClasses() {
        let c = KitchenVocab.classifier(temperature: 100)
        let q = EmbeddingMath.normalized([0.3, 0, 0, 0.95, 0, 0])
        XCTAssertEqual(c.classify(q, detector: nil, taught: [])[0].id, "bottle")
        let r = c.classify(q, detector: KitchenVocab.cup(0.9), taught: [])
        XCTAssertEqual(r[0].id, "cup")
        XCTAssertFalse(r.contains { $0.id == "bottle" })
        let d = try! XCTUnwrap(c.distribution(q, detector: KitchenVocab.cup(0.9)))
        XCTAssertEqual(d[3], 0)
        // La masse écartée n'est pas redistribuée : rien n'est affirmé avec assurance.
        XCTAssertLessThan(d.reduce(0, +), 0.01)
        // Détecteur peu sûr : pas d'exclusion.
        XCTAssertEqual(c.classify(q, detector: KitchenVocab.cup(0.5), taught: [])[0].id, "bottle")
    }

    func testCupIsNotRenamedShotGlassWhenDetectorIsSure() {
        let c = KitchenVocab.classifier(temperature: 10)
        let q = EmbeddingMath.normalized([0.55, 0.5, 0.6, 0, 0, 0])
        var sure = RecognitionEvidence()
        sure.add(c.view(q, detector: KitchenVocab.cup(0.9), taught: []))
        XCTAssertEqual(sure.level, .family)
        XCTAssertEqual(sure.top?.name, "tasse")
        XCTAssertGreaterThan(sure.top?.score ?? 0, 0.95)
        XCTAssertTrue(sure.alternatives.contains { $0.id == "shot_glass" })
        // Sans détecteur, le vocabulaire est assez net pour le nom précis.
        var alone = RecognitionEvidence()
        alone.add(c.view(q, detector: nil, taught: []))
        XCTAssertEqual(alone.level, .precise)
        XCTAssertEqual(alone.top?.name, "verre à shot")
        XCTAssertEqual(alone.top?.score ?? 0, 0.513, accuracy: 0.01)
    }

    func testViewContentsAndPersonNeverClassified() {
        let c = KitchenVocab.classifier(temperature: 10)
        let q = EmbeddingMath.normalized([0.55, 0.5, 0.6, 0, 0, 0])
        let v = c.view(q, detector: KitchenVocab.cup(0.9), taught: [], weight: 0.6)
        XCTAssertEqual(v.weight, 0.6)
        XCTAssertTrue(v.detectorSure)
        XCTAssertEqual(v.detectorParent, "cup")
        XCTAssertEqual(v.entries.first?.id, "shot_glass")
        XCTAssertEqual(v.entries.first?.parent, "cup")
        XCTAssertFalse(v.entries.contains { $0.id == "bottle" })
        XCTAssertEqual(v.families.first?.id, "cup")
        XCTAssertEqual(v.families.first?.score ?? 0, 0.998, accuracy: 0.005)
        XCTAssertEqual(v.categories["Cuisine et vaisselle"] ?? 0, 0.998, accuracy: 0.005)
        XCTAssertNotNil(v.thresholds)

        let person = Detection(classIndex: 0, label: "person", score: 0.9, box: NRect(x: 0, y: 0, width: 0.5, height: 0.9))
        let taught = TaughtObject(id: "t", name: "x", createdAt: 0, embeddings: [q])
        let pv = c.view(q, detector: person, taught: [taught])
        XCTAssertTrue(pv.entries.isEmpty)
        XCTAssertTrue(pv.taught.isEmpty)
        var e = RecognitionEvidence()
        e.add(pv)
        XCTAssertEqual(e.top?.name, "personne")
        XCTAssertNil(c.distribution(q, detector: person))
    }

    func testRowBiasShiftsRanking() {
        let q = EmbeddingMath.normalized([0, 0, 0, 0, 0.7, 0.69])
        XCTAssertEqual(KitchenVocab.classifier().classify(q, detector: nil, taught: [])[0].id, "stapler")
        let bias: [Float] = [0, 0, 0, 0, -0.05, 0]
        XCTAssertEqual(KitchenVocab.classifier(bias: bias).classify(q, detector: nil, taught: [])[0].id, "tape_dispenser")
        // Biais de mauvaise taille ou non fini : ignoré.
        XCTAssertTrue(KitchenVocab.classifier(bias: [0, 0]).rowBias.isEmpty)
        XCTAssertTrue(KitchenVocab.classifier(bias: [0, 0, 0, 0, .nan, 0]).rowBias.isEmpty)
    }
}

final class RecognitionEvidenceTests: XCTestCase {

    func testProvisionalAtOnceThenConfirmed() {
        var e = RecognitionEvidence()
        XCTAssertTrue(e.isEmpty)
        XCTAssertEqual(e.state, .empty)
        e.add(makeView([("mug", 0.7), ("cup", 0.2)]))
        XCTAssertEqual(e.state, .provisional)
        XCTAssertEqual(e.top?.id, "mug")
        XCTAssertEqual(e.top?.score ?? 0, 0.7, accuracy: 1e-9)
        e.add(makeView([("mug", 0.7), ("cup", 0.2)]))
        XCTAssertEqual(e.state, .confirmed)
        XCTAssertTrue(e.isConfirmed)
        XCTAssertEqual(e.top?.id, "mug")
        XCTAssertEqual(e.ranked.first?.id, "mug")
        XCTAssertEqual(e.ranked.dropFirst().first?.id, "cup")
        XCTAssertEqual(e.viewCount, 2)
    }

    func testSingleSharpViewConfirmsImmediatelyButNotASmallOne() {
        var sharp = RecognitionEvidence()
        sharp.add(makeView([("mug", 0.9)]))
        XCTAssertTrue(sharp.isConfirmed)
        var small = RecognitionEvidence()
        small.add(makeView([("mug", 0.9)], weight: 0.5))
        XCTAssertEqual(small.state, .provisional)
    }

    func testConfirmedNameResistsAContradictionThenYieldsToSustainedEvidence() {
        var e = RecognitionEvidence()
        e.add(makeView([("mug", 0.7)]))
        e.add(makeView([("mug", 0.7)]))
        XCTAssertTrue(e.isConfirmed)
        e.add(makeView([("cup", 0.7)]))
        XCTAssertEqual(e.top?.id, "mug")
        XCTAssertTrue(e.isConfirmed)
        e.add(makeView([("cup", 0.7)]))
        XCTAssertEqual(e.top?.id, "mug", "une contradiction non répétée assez longtemps ne change pas un nom confirmé")
        e.add(makeView([("cup", 0.7)]))
        e.add(makeView([("cup", 0.7)]))
        XCTAssertEqual(e.top?.id, "cup")
        XCTAssertTrue(e.isConfirmed)
    }

    func testLowWeightViewBarelyMatters() {
        var e = RecognitionEvidence()
        e.add(makeView([("mug", 0.8)]))
        e.add(makeView([("mug", 0.8)]))
        e.add(makeView([("cup", 0.95)], weight: 0.2))
        XCTAssertEqual(e.top?.id, "mug")
        XCTAssertGreaterThan(e.score(ofEntry: "mug"), 0.65)
        XCTAssertLessThan(e.score(ofEntry: "cup"), 0.15)
        // Poids nul ou vue vide : ignorées.
        let before = e
        e.add(makeView([("cup", 1)], weight: 0))
        e.add(makeView([]))
        XCTAssertEqual(e, before)
    }

    func testMorePreciseStableDecisionReplacesConfirmedFamily() {
        var e = RecognitionEvidence()
        let fam = [("cup", "tasse", 0.9)]
        e.add(makeView([("cup", 0.3), ("mug", 0.3)], families: fam))
        e.add(makeView([("cup", 0.3), ("mug", 0.3)], families: fam))
        XCTAssertEqual(e.level, .family)
        XCTAssertEqual(e.top?.name, "tasse")
        XCTAssertTrue(e.isConfirmed)
        e.add(makeView([("mug", 0.8)], families: fam))
        XCTAssertEqual(e.level, .family)
        e.add(makeView([("mug", 0.8)], families: fam))
        XCTAssertEqual(e.level, .precise)
        XCTAssertEqual(e.top?.id, "mug")
        XCTAssertTrue(e.isConfirmed)
    }

    func testAbstainsToCategoryThenToObject() {
        var cat = RecognitionEvidence()
        cat.add(makeView([("stapler", 0.3), ("tape_dispenser", 0.3)], categories: ["Bureau et papeterie": 0.9]))
        XCTAssertEqual(cat.level, .category)
        XCTAssertEqual(cat.top?.name, "objet")
        XCTAssertEqual(cat.top?.category, "Bureau et papeterie")
        XCTAssertTrue(cat.alternatives.contains { $0.id == "stapler" })

        var unknown = RecognitionEvidence()
        for _ in 0..<6 {
            unknown.add(makeView([("a", 0.1), ("b", 0.1)], categories: ["X": 0.3, "Y": 0.3]))
        }
        XCTAssertEqual(unknown.level, .unknown)
        XCTAssertEqual(unknown.top?.name, "objet")
        XCTAssertEqual(unknown.state, .provisional, "« objet » n'est jamais confirmé")
    }

    func testTaughtObjectWins() {
        var e = RecognitionEvidence()
        e.add(makeView([("mug", 0.6)], taught: [("ma tasse", 0.9)]))
        XCTAssertEqual(e.level, .taught)
        XCTAssertEqual(e.top?.id, "taught:ma tasse")
        XCTAssertTrue(e.isConfirmed)
    }

    func testOldEvidenceFades() {
        var e = RecognitionEvidence()
        for _ in 0..<3 { e.add(makeView([("mug", 0.8)])) }
        for _ in 0..<12 { e.add(makeView([("cup", 0.8)])) }
        XCTAssertEqual(e.top?.id, "cup")
        XCTAssertLessThan(e.score(ofEntry: "mug"), 0.1)
    }

    func testThresholdsFollowTheViewUnlessFixed() {
        var strict = RecognitionThresholds()
        strict.precise = 0.8
        var v = makeView([("mug", 0.7)])
        v.thresholds = strict
        var follows = RecognitionEvidence()
        follows.add(v)
        XCTAssertNotEqual(follows.level, .precise)
        var fixed = RecognitionEvidence(thresholds: RecognitionThresholds())
        fixed.add(v)
        XCTAssertEqual(fixed.level, .precise)
        var wild = RecognitionThresholds()
        wild.precise = 3
        wild.family = .nan
        XCTAssertEqual(wild.clamped().precise, 0.98)
        XCTAssertEqual(wild.clamped().family, RecognitionThresholds().family)
    }

    func testCompatibilityWithGuessLists() {
        var e = RecognitionEvidence()
        e.add([])
        XCTAssertTrue(e.isEmpty)
        let mug = ObjectGuess(id: "mug", name: "mug", article: "un mug", category: "Cuisine et vaisselle", usage: nil,
                              score: 0.8, similarity: 0.3, source: .vocabulary, parent: "cup")
        let cup = ObjectGuess(id: "cup", name: "tasse", article: "une tasse", category: "Cuisine et vaisselle",
                              usage: nil, score: 0.1, similarity: 0.2, source: .vocabulary, parent: "cup")
        e.add([mug, cup])
        XCTAssertEqual(e.top?.id, "mug")
        XCTAssertEqual(e.ranked.map { $0.id }, ["mug", "cup"])

        // Vecteur inutilisable : seule l'hypothèse du détecteur → son nom, pas « objet ».
        var det = RecognitionEvidence()
        det.add([ObjectGuess(id: "cup", name: "tasse", article: "une tasse", category: nil, usage: nil, score: 0.7,
                             similarity: 0, source: .detector, parent: "cup")])
        XCTAssertEqual(det.level, .detector)
        XCTAssertEqual(det.top?.name, "tasse")
        var proposal = RecognitionEvidence()
        proposal.add([ObjectGuess(id: "object", name: "objet", article: "un objet", category: nil, usage: nil,
                                  score: 0.8, similarity: 0, source: .detector)])
        XCTAssertEqual(proposal.level, .unknown)
    }
}

final class ViewQualityAndSchedulerTests: XCTestCase {

    func testViewWeights() {
        let image = NSize(width: 1920, height: 1080)
        let big = ViewQuality.weight(box: NRect(x: 0.3, y: 0.3, width: 0.3, height: 0.3), imageSize: image)
        let small = ViewQuality.weight(box: NRect(x: 0.3, y: 0.3, width: 0.01, height: 0.01), imageSize: image)
        let cut = ViewQuality.weight(box: NRect(x: 0, y: 0.3, width: 0.3, height: 0.3), imageSize: image)
        let moving = ViewQuality.weight(box: NRect(x: 0.3, y: 0.3, width: 0.3, height: 0.3), imageSize: image, motion: 1)
        let wide = ViewQuality.weight(box: NRect(x: 0.3, y: 0.3, width: 0.3, height: 0.3), imageSize: image, wide: true)
        XCTAssertEqual(big, 1, accuracy: 1e-9)
        XCTAssertEqual(small, 0.15, accuracy: 1e-9)
        XCTAssertEqual(cut, 0.7, accuracy: 1e-9)
        XCTAssertEqual(moving, 0.4, accuracy: 1e-9)
        XCTAssertEqual(wide, ViewQuality.wideCropFactor, accuracy: 1e-9)
        XCTAssertEqual(ViewQuality.weight(box: .zero), 0)
        let a = NRect(x: 0.4, y: 0.4, width: 0.1, height: 0.1)
        XCTAssertEqual(ViewQuality.motion(previous: nil, current: a, dt: 0.1), 0)
        XCTAssertEqual(ViewQuality.motion(previous: NRect(x: 0.3, y: 0.4, width: 0.1, height: 0.1), current: a, dt: 0.5),
                       1, accuracy: 1e-9)
        XCTAssertEqual(ViewQuality.motion(previous: NRect(x: 0.39, y: 0.4, width: 0.1, height: 0.1), current: a, dt: 0.5),
                       0.1, accuracy: 1e-9)
    }

    func testWideBox() {
        let w = EmbeddingScheduler.wideBox(NRect(x: 0.45, y: 0.45, width: 0.1, height: 0.1))
        XCTAssertEqual(w.minX, 0.43, accuracy: 1e-9)
        XCTAssertEqual(w.maxX - w.minX, 0.14, accuracy: 1e-9)
        let edge = EmbeddingScheduler.wideBox(NRect(x: 0, y: 0, width: 0.5, height: 0.5))
        XCTAssertEqual(edge.minX, 0, accuracy: 1e-12)
        XCTAssertEqual(edge.maxX, 0.6, accuracy: 1e-9)
        XCTAssertTrue(EmbeddingScheduler.isWide(requested: w, reference: NRect(x: 0.45, y: 0.45, width: 0.1, height: 0.1)))
        XCTAssertFalse(EmbeddingScheduler.isWide(requested: NRect(x: 0.45, y: 0.45, width: 0.1, height: 0.1),
                                                 reference: NRect(x: 0.45, y: 0.45, width: 0.1, height: 0.1)))
    }

    func testPlanOrder() {
        let s = EmbeddingScheduler()
        let now = 10.0
        let box = NRect(x: 0.2, y: 0.2, width: 0.2, height: 0.2)
        let candidates = [
            CropCandidate(key: 4, box: box, role: .track, state: .confirmed, views: 5, lastEmbeddingAt: 7, lastBox: box),
            CropCandidate(key: 5, box: box, role: .track, state: .confirmed, views: 5, lastEmbeddingAt: 9, lastBox: box),
            CropCandidate(key: 3, box: box, role: .track, state: .provisional, views: 1, lastEmbeddingAt: 9.5, lastBox: box),
            CropCandidate(key: 2, box: NRect(x: 0.6, y: 0.6, width: 0.05, height: 0.05), role: .track, state: .empty),
            CropCandidate(key: 1, box: NRect(x: 0.6, y: 0.1, width: 0.3, height: 0.3), role: .track, state: .empty),
            CropCandidate(key: 9, box: box, role: .reidentification, state: .confirmed, lastEmbeddingAt: 1),
            CropCandidate(key: 7, box: box, role: .selection, state: .provisional, views: 0),
        ]
        let plan = s.plan(candidates, now: now, limit: 10)
        XCTAssertEqual(plan.map { $0.key }, [7, 7, 9, 1, 2, 3, 4])
        XCTAssertEqual(plan.map { $0.kind }, [.tight, .wide, .tight, .tight, .tight, .tight, .tight])
        XCTAssertEqual(plan[1].box, EmbeddingScheduler.wideBox(box))
        XCTAssertEqual(s.plan(candidates, now: now, limit: 2).map { $0.kind }, [.tight, .wide])
        XCTAssertTrue(s.plan(candidates, now: now, limit: 0).isEmpty)
    }

    func testSelectionCadence() {
        let s = EmbeddingScheduler()
        let box = NRect(x: 0.2, y: 0.2, width: 0.2, height: 0.2)
        let unconfirmed = CropCandidate(key: 7, box: box, role: .selection, state: .provisional, views: 4,
                                        lastEmbeddingAt: 9.99)
        // v0.5 : paire serré + large (fusionnée en une vue) pendant les 6 premières vues, puis serré seul.
        XCTAssertEqual(s.plan([unconfirmed], now: 10, limit: 3).map { $0.kind }, [.tight, .wide], "à chaque image, avec large")
        var late = unconfirmed
        late.views = 6
        XCTAssertEqual(s.plan([late], now: 10, limit: 3).map { $0.kind }, [.tight], "sans large après 6 vues")
        let confirmed = CropCandidate(key: 7, box: box, role: .selection, state: .confirmed, views: 6, lastEmbeddingAt: 9.7)
        XCTAssertTrue(s.plan([confirmed], now: 10, limit: 3).isEmpty)
        XCTAssertEqual(s.plan([confirmed], now: 10.6, limit: 3).map { $0.kind }, [.tight, .wide], "rafraîchi par une paire")
        XCTAssertEqual(s.plan([confirmed], now: 10.6, limit: 1).map { $0.kind }, [.tight])
        let teaching = CropCandidate(key: 7, box: box, role: .selection, state: .confirmed, views: 6,
                                     lastEmbeddingAt: 9.99, teaching: true)
        XCTAssertEqual(s.plan([teaching], now: 10, limit: 3).map { $0.kind }, [.tight])
        // Boîte confirmée qui a beaucoup bougé : rafraîchie avant 2 s.
        let moved = CropCandidate(key: 4, box: NRect(x: 0.5, y: 0.5, width: 0.2, height: 0.2), role: .track,
                                  state: .confirmed, views: 3, lastEmbeddingAt: 9.5, lastBox: box)
        XCTAssertEqual(s.plan([moved], now: 10, limit: 3).count, 1)
    }

    // MARK: v0.5 — fusion serré + large (probabilités, poids 0,7)

    func testFusedViewAveragesProbabilities() {
        let c = KitchenVocab.classifier(temperature: 10)
        let tight = EmbeddingMath.normalized([0.6, 0.5, 0, 0, 0, 0])    // serré : plutôt « tasse »
        let wide = EmbeddingMath.normalized([0.3, 0.9, 0, 0, 0, 0])     // large : nettement « mug »
        let pt = try! XCTUnwrap(c.distribution(tight, detector: nil))
        let pw = try! XCTUnwrap(c.distribution(wide, detector: nil))
        let v = c.fusedView(tight: tight, wide: wide, detector: nil, taught: [], weight: 0.9)
        XCTAssertEqual(v.weight, 0.9)
        XCTAssertEqual(v.entries.count, KitchenVocab.entries.count)
        for e in v.entries {
            let i = try! XCTUnwrap(KitchenVocab.entries.firstIndex { $0.id == e.id })
            XCTAssertEqual(e.score, (pt[i] + 0.7 * pw[i]) / 1.7, accuracy: 1e-9)
        }
        // Classement par probabilité fusionnée : le contexte fait basculer tasse → mug.
        XCTAssertEqual(c.view(tight, detector: nil, taught: []).entries.first?.id, "cup")
        XCTAssertEqual(v.entries.first?.id, "mug")
        let familyMass = (0..<3).map { (pt[$0] + 0.7 * pw[$0]) / 1.7 }.reduce(0, +)
        XCTAssertEqual(v.families.first { $0.id == "cup" }?.score ?? 0, familyMass, accuracy: 1e-9)
        XCTAssertEqual(v.categories["Cuisine et vaisselle"] ?? 0,
                       (0..<4).map { (pt[$0] + 0.7 * pw[$0]) / 1.7 }.reduce(0, +), accuracy: 1e-9)
        // Poids du large réglable : 0 → serré seul.
        XCTAssertEqual(c.fusedView(tight: tight, wide: wide, detector: nil, taught: [], wideWeight: 0),
                       c.view(tight, detector: nil, taught: []))
    }

    func testFusedViewFallbacksAndPerson() {
        let c = KitchenVocab.classifier(temperature: 10)
        let tight = EmbeddingMath.normalized([0.6, 0.5, 0, 0, 0, 0])
        let wide = EmbeddingMath.normalized([0.3, 0.9, 0, 0, 0, 0])
        XCTAssertEqual(c.fusedView(tight: tight, wide: [], detector: nil, taught: []),
                       c.view(tight, detector: nil, taught: []))
        XCTAssertEqual(c.fusedView(tight: [], wide: wide, detector: nil, taught: []),
                       c.view(wide, detector: nil, taught: [], weight: 0.7))
        let person = Detection(classIndex: 0, label: "person", score: 0.9, box: NRect(x: 0, y: 0, width: 0.5, height: 0.9))
        let pv = c.fusedView(tight: tight, wide: wide, detector: person, taught: [])
        XCTAssertTrue(pv.entries.isEmpty)
        XCTAssertTrue(pv.taught.isEmpty)
        // Détecteur très sûr : les classes COCO écartées restent à 0 dans la fusion.
        let bottleLike = EmbeddingMath.normalized([0.3, 0, 0, 0.95, 0, 0])
        let sure = c.fusedView(tight: bottleLike, wide: bottleLike, detector: KitchenVocab.cup(0.9), taught: [])
        XCTAssertFalse(sure.entries.contains { $0.id == "bottle" })
        XCTAssertEqual(sure.entries.first?.parent, "cup")
    }
}
