import XCTest
@testable import NexusCore

final class OpenVocabularyTests: XCTestCase {

    private func det(_ label: String, _ score: Double) -> Detection {
        Detection(classIndex: COCO.index(of: label) ?? -1, label: label, score: score,
                  box: NRect(x: 0.4, y: 0.4, width: 0.2, height: 0.2))
    }

    private let proposal = Detection(classIndex: -1, label: "object", score: 0.9,
                                     box: NRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2))

    // MARK: Vocabulaire seul

    func testPreciseVocabularyEntryWithFrenchName() {
        let c = TinyVocab.classifier()
        let r = c.classify([0, 0, 0, 1], detector: nil, taught: [])
        XCTAssertEqual(r.count, 4)
        XCTAssertEqual(r[0].id, "stapler")
        XCTAssertEqual(r[0].name, "agrafeuse")
        XCTAssertEqual(r[0].article, "une agrafeuse")
        XCTAssertEqual(r[0].category, "Bureau et papeterie")
        XCTAssertEqual(r[0].usage, "Sert à agrafer des feuilles.")
        XCTAssertEqual(r[0].source, .vocabulary)
        XCTAssertEqual(r[0].similarity, 1, accuracy: 1e-6)
        XCTAssertGreaterThan(r[0].score, 0.99)
        XCTAssertTrue(c.isConfident(r[0]))
        for i in 1..<r.count { XCTAssertGreaterThanOrEqual(r[i - 1].score, r[i].score) }
    }

    func testEmbeddingIsNormalizedBeforeComparison() {
        let c = TinyVocab.classifier()
        let a = c.classify([0, 0, 0, 7], detector: nil, taught: [])
        let b = c.classify([0, 0, 0, 1], detector: nil, taught: [])
        XCTAssertEqual(a, b)
    }

    func testScoresAreAProbabilityDistributionAndDeterministic() {
        let c = TinyVocab.classifier { $0.temperature = 5 }
        let q: [Float] = [0.3, 0.5, 0.2, 0.6]
        let r1 = c.classify(q, detector: nil, taught: [])
        let r2 = c.classify(q, detector: nil, taught: [])
        XCTAssertEqual(r1, r2)
        let sum = r1.reduce(0) { $0 + $1.score }
        XCTAssertEqual(sum, 1, accuracy: 1e-9)
        XCTAssertEqual(Set(r1.map { $0.id }).count, r1.count)
        XCTAssertEqual(r1[0].id, "stapler")
    }

    func testLowConfidenceIsStillReturnedButNotConfident() {
        let c = TinyVocab.classifier { $0.temperature = 1 }
        let r = c.classify([0.5, 0.5, 0.5, 0.5], detector: nil, taught: [])
        XCTAssertEqual(r.count, 4)
        XCTAssertEqual(r[0].score, 0.25, accuracy: 1e-6)
        XCTAssertFalse(c.isConfident(r[0]))
    }

    func testMaxResults() {
        let c = TinyVocab.classifier { $0.maxResults = 2 }
        XCTAssertEqual(c.classify([0.1, 0.2, 0.3, 0.4], detector: nil, taught: []).count, 2)
    }

    // MARK: Fusion avec le détecteur

    func testFinerEntryUnderSameCOCOParentIsKept() {
        // Mug légèrement devant tasse ; le détecteur dit « cup » : les deux ont le bonus, le mug reste en tête.
        let c = TinyVocab.classifier()
        let r = c.classify([0.7, 0.714, 0, 0], detector: det("cup", 0.9), taught: [])
        XCTAssertEqual(r[0].id, "mug")
        XCTAssertEqual(r[0].source, .vocabulary)
        XCTAssertEqual(r[1].id, "cup")
    }

    func testCocoAgreementBonusFlipsCloseCall() {
        let c = TinyVocab.classifier()
        let q: [Float] = [0.5, 0, 0.51, 0]
        XCTAssertEqual(c.classify(q, detector: nil, taught: [])[0].id, "bottle")
        // Détecteur peu sûr (sous detectorTrust) : seul le bonus de +0,03 joue.
        let r = c.classify(q, detector: det("cup", 0.4), taught: [])
        XCTAssertEqual(r[0].id, "cup")
        XCTAssertEqual(r[0].source, .vocabulary)
    }

    func testTrustedDetectorWinsOverHesitantVocabulary() {
        let c = TinyVocab.classifier { $0.temperature = 1 }
        let q: [Float] = [0, 0, 0.6, 0.8]
        // Sans détecteur fiable : agrafeuse en tête mais avec un score < 0,5.
        let weak = c.classify(q, detector: det("cup", 0.5), taught: [])
        XCTAssertEqual(weak[0].id, "stapler")
        XCTAssertLessThan(weak[0].score, 0.5)
        // Détecteur à 0,8 en désaccord : la tasse passe devant, avec le score du détecteur.
        let strong = c.classify(q, detector: det("cup", 0.8), taught: [])
        XCTAssertEqual(strong[0].id, "cup")
        XCTAssertEqual(strong[0].name, "tasse")
        XCTAssertEqual(strong[0].source, .detector)
        XCTAssertEqual(strong[0].score, 0.8, accuracy: 1e-12)
        XCTAssertEqual(strong[1].id, "stapler")
        XCTAssertEqual(strong.filter { $0.id == "cup" }.count, 1)
    }

    func testConfidentVocabularyBeatsConfidentDetector() {
        let c = TinyVocab.classifier()
        let r = c.classify([0, 0, 0, 1], detector: det("cup", 0.95), taught: [])
        XCTAssertEqual(r[0].id, "stapler")
        XCTAssertEqual(r[0].source, .vocabulary)
    }

    func testProposalGivesNoDetectorHint() {
        let c = TinyVocab.classifier { $0.temperature = 1 }
        let r = c.classify([0.5, 0, 0.51, 0], detector: proposal, taught: [])
        XCTAssertEqual(r[0].id, "bottle")
        XCTAssertEqual(r[0].source, .vocabulary)
        XCTAssertFalse(r.contains { $0.source == .detector })
    }

    func testPersonDetectionIsNeverClassified() {
        let c = TinyVocab.classifier()
        let taught = TaughtObject(id: "t1", name: "quelqu'un", createdAt: 0, embeddings: [[0, 0, 0, 1]])
        let r = c.classify([0, 0, 0, 1], detector: det("person", 0.9), taught: [taught])
        XCTAssertEqual(r.count, 1)
        XCTAssertEqual(r[0].name, "personne")
        XCTAssertEqual(r[0].id, "person")
        XCTAssertTrue(r[0].isPerson)
        XCTAssertEqual(r[0].source, .detector)
    }

    func testUnusableOrMismatchedEmbeddingFallsBackToDetector() {
        let c = TinyVocab.classifier()
        let r = c.classify([1, 0, 0], detector: det("cup", 0.7), taught: [])
        XCTAssertEqual(r.count, 1)
        XCTAssertEqual(r[0].id, "cup")
        XCTAssertEqual(r[0].source, .detector)
        XCTAssertEqual(r[0].score, 0.7, accuracy: 1e-12)
        XCTAssertEqual(c.classify([0, 0, 0, 0], detector: det("bottle", 0.6), taught: [])[0].id, "bottle")
        XCTAssertEqual(c.classify([], detector: nil, taught: []), [])
        XCTAssertEqual(c.classify([Float.nan, 0, 0, 1], detector: nil, taught: []), [])
    }

    func testGuessForDetector() {
        let c = TinyVocab.classifier()
        let cup = c.guess(forDetector: det("cup", 0.66))
        XCTAssertEqual(cup.id, "cup")
        XCTAssertEqual(cup.article, "une tasse")
        XCTAssertEqual(cup.usage, "Sert à boire des boissons.")
        XCTAssertEqual(cup.category, "Cuisine et vaisselle")
        XCTAssertEqual(cup.similarity, 0)
        // Classe COCO absente du vocabulaire : base de connaissances embarquée.
        let bike = c.guess(forDetector: det("bicycle", 0.5))
        XCTAssertEqual(bike.name, "vélo")
        XCTAssertEqual(bike.article, "un vélo")
        XCTAssertEqual(bike.source, .detector)
        XCTAssertNotNil(bike.usage)
        let obj = c.guess(forDetector: proposal)
        XCTAssertEqual(obj.name, "objet")
        XCTAssertEqual(obj.article, "un objet")
        let person = c.guess(forDetector: det("person", 0.8))
        XCTAssertEqual(person.name, "personne")
        XCTAssertNil(person.usage)
        XCTAssertEqual(c.guess(forDetector: det("cup", 3)).score, 1)
    }

    // MARK: Objets appris

    func testTaughtObjectComesFirst() {
        let c = TinyVocab.classifier()
        let taught = TaughtObject(id: "abc", name: "ma gourde", createdAt: 0,
                                  embeddings: [EmbeddingMath.normalized([0.6, 0.8, 0, 0])])
        let r = c.classify([0.6, 0.75, 0.1, 0], detector: det("bottle", 0.9), taught: [taught])
        XCTAssertEqual(r[0].id, "taught:abc")
        XCTAssertEqual(r[0].taughtObjectID, "abc")
        XCTAssertEqual(r[0].name, "ma gourde")
        XCTAssertEqual(r[0].source, .taught)
        XCTAssertGreaterThan(r[0].similarity, 0.99)
        XCTAssertGreaterThan(r[0].score, 0.95)
        XCTAssertTrue(r.count > 1)
        XCTAssertNotEqual(r[1].source, .taught)
    }

    func testTaughtObjectBelowThresholdIsIgnored() {
        let c = TinyVocab.classifier()
        let taught = TaughtObject(id: "abc", name: "ma gourde", createdAt: 0, embeddings: [[1, 0, 0, 0]])
        let r = c.classify([0, 0, 0, 1], detector: nil, taught: [taught])
        XCTAssertFalse(r.contains { $0.source == .taught })
        // Cosinus 0,85 (seuil 0,80) : score 0,55 + 0,45 × 0,25 = 0,6625.
        let edge = c.classify([0.85, 0.5268, 0, 0], detector: nil, taught: [taught])
        XCTAssertEqual(edge[0].source, .taught)
        XCTAssertEqual(edge[0].score, 0.6625, accuracy: 1e-3)
        // Sous le seuil (cosinus 0,75) : ignoré.
        let below = c.classify([0.75, 0.6614, 0, 0], detector: nil, taught: [taught])
        XCTAssertNotEqual(below[0].source, .taught)
    }

    func testSeveralTaughtObjectsSortedBySimilarity() {
        let c = TinyVocab.classifier()
        let a = TaughtObject(id: "a", name: "a", createdAt: 0, embeddings: [EmbeddingMath.normalized([1, 0.3, 0, 0])])
        let b = TaughtObject(id: "b", name: "b", createdAt: 0, embeddings: [EmbeddingMath.normalized([1, 0.1, 0, 0])])
        let r = c.classify([1, 0.05, 0, 0], detector: nil, taught: [a, b])
        XCTAssertEqual(r[0].id, "taught:b")
        XCTAssertEqual(r[1].id, "taught:a")
    }

    // MARK: Chargement complet (JSON + matrice binary16)

    func testLoaderEndToEndWithHalfFloatMatrix() throws {
        let vocabulary = try Vocabulary.load(from: Data(TinyVocab.json.utf8))
        let flat = TinyVocab.rows.flatMap { $0 }
        let data = HalfFloat.encode(flat)
        XCTAssertEqual(data.count, 4 * 4 * 2)
        let matrix = try XCTUnwrap(EmbeddingMatrix(halfData: data, dim: 4))
        XCTAssertEqual(matrix.rows, vocabulary.count)
        let c = OpenVocabClassifier(vocabulary: vocabulary, text: matrix)
        XCTAssertEqual(c.dim, 4)
        XCTAssertEqual(c.usableCount, 4)
        let r = c.classify([0.05, 0.02, 0.99, 0.01], detector: det("bottle", 0.8), taught: [])
        XCTAssertEqual(r.first?.id, "bottle")
        XCTAssertEqual(r.first?.article, "une bouteille")
    }

    func testMatrixWithFewerRowsThanEntries() {
        let c = OpenVocabClassifier(vocabulary: TinyVocab.vocabulary(),
                                    text: EmbeddingMatrix(rowVectors: Array(TinyVocab.rows.prefix(2))))
        XCTAssertEqual(c.usableCount, 2)
        let r = c.classify([0, 1, 0, 0], detector: nil, taught: [])
        XCTAssertEqual(r.count, 2)
        XCTAssertEqual(r[0].id, "mug")
    }

    func testObjectGuessCodableRoundTrip() throws {
        let g = ObjectGuess(id: "mug", name: "mug", article: "un mug", category: "Cuisine et vaisselle", usage: nil,
                            score: 0.8, similarity: 0.31, source: .vocabulary)
        let back = try JSONDecoder().decode(ObjectGuess.self, from: JSONEncoder().encode(g))
        XCTAssertEqual(back, g)
        XCTAssertNil(g.taughtObjectID)
    }
}
