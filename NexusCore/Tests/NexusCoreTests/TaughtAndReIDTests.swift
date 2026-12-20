import XCTest
@testable import NexusCore

/// Vecteurs « one-hot » de dimension 32 : orthogonaux deux à deux, donc tous divers.
private func oneHot(_ i: Int, dim: Int = 32) -> [Float] {
    var v = [Float](repeating: 0, count: dim)
    v[i % dim] = 1
    return v
}

final class TaughtObjectStoreTests: XCTestCase {

    func testAddNormalizesAndSkipsNearDuplicates() {
        var store = TaughtObjectStore()
        let o = store.add(name: "  Ma gourde ", embeddings: [[2, 0, 0], [3, 0.01, 0], [0, 4, 0]], now: 10)
        XCTAssertEqual(o.name, "Ma gourde")
        XCTAssertEqual(o.createdAt, 10)
        XCTAssertEqual(o.embeddings.count, 2)
        XCTAssertEqual(o.embeddings[0], [1, 0, 0])
        XCTAssertEqual(o.embeddings[1], [0, 1, 0])
        XCTAssertEqual(store.objects.count, 1)
        XCTAssertFalse(o.id.isEmpty)
    }

    func testSamplesAreCappedAt24() {
        var store = TaughtObjectStore()
        let o = store.add(name: "clé", embeddings: (0..<30).map { oneHot($0) }, now: 0)
        XCTAssertEqual(o.embeddings.count, TaughtObjectStore.maxSamplesPerObject)
        XCTAssertEqual(o.embeddings.count, 24)
        store.addSamples(id: o.id, embeddings: [oneHot(31)])
        XCTAssertEqual(store.object(id: o.id)?.embeddings.count, 24)
    }

    func testAddSamplesAndSameNameMerges() {
        var store = TaughtObjectStore()
        let o = store.add(name: "Lampe", embeddings: [oneHot(0)], now: 0)
        store.addSamples(id: o.id, embeddings: [oneHot(0), oneHot(1)])
        XCTAssertEqual(store.object(id: o.id)?.embeddings.count, 2)
        let again = store.add(name: "lampe", embeddings: [oneHot(2)], now: 5)
        XCTAssertEqual(again.id, o.id)
        XCTAssertEqual(again.embeddings.count, 3)
        XCTAssertEqual(store.objects.count, 1)
        // Id inconnu : rien.
        store.addSamples(id: "nope", embeddings: [oneHot(3)])
        XCTAssertEqual(store.objects.count, 1)
        // Dimension différente : ignorée.
        store.addSamples(id: o.id, embeddings: [[1, 0]])
        XCTAssertEqual(store.object(id: o.id)?.embeddings.count, 3)
    }

    func testBestMatchRemoveAndRemoveAll() {
        var store = TaughtObjectStore()
        XCTAssertNil(store.bestMatch(oneHot(0)))
        let a = store.add(name: "a", embeddings: [oneHot(0), oneHot(1)], now: 0)
        let b = store.add(name: "b", embeddings: [oneHot(2)], now: 1)
        let m = store.bestMatch([0, 0.2, 1] + [Float](repeating: 0, count: 29))
        XCTAssertEqual(m?.object.id, b.id)
        XCTAssertEqual(m?.similarity ?? 0, 1 / (1.04).squareRoot(), accuracy: 1e-5)
        XCTAssertEqual(store.bestMatch(oneHot(1))?.object.id, a.id)
        XCTAssertNil(store.bestMatch([Float](repeating: 0, count: 32)))
        store.remove(id: b.id)
        XCTAssertEqual(store.objects.map { $0.id }, [a.id])
        store.removeAll()
        XCTAssertTrue(store.objects.isEmpty)
    }

    func testCodableRoundTrip() throws {
        var store = TaughtObjectStore()
        store.add(name: "mug bleu", embeddings: [oneHot(0, dim: 4), EmbeddingMath.normalized([0.3, 0.4, 0, 0.5])], now: 42)
        store.add(name: "agrafeuse", embeddings: [oneHot(3, dim: 4)], now: 43)
        let data = try JSONEncoder().encode(store)
        let back = try JSONDecoder().decode(TaughtObjectStore.self, from: data)
        XCTAssertEqual(back, store)
        XCTAssertEqual(back.objects.count, 2)
        XCTAssertEqual(back.objects[0].createdAt, 42)
    }

    func testNonFiniteVectorsAreIgnored() {
        var store = TaughtObjectStore()
        let o = store.add(name: "x", embeddings: [[Float.nan, 1], [Float.infinity, 0], [0, 0], [1, 0]], now: 0)
        XCTAssertEqual(o.embeddings, [[1, 0]])
    }
}

final class TeachingSessionTests: XCTestCase {

    func testMinIntervalAndCompletion() {
        var s = TeachingSession(name: "clé", targetSamples: 3, minInterval: 0.15)
        XCTAssertEqual(s.progress, 0)
        XCTAssertTrue(s.offer(oneHot(0), at: 0.0))
        XCTAssertFalse(s.offer(oneHot(1), at: 0.1), "trop tôt")
        XCTAssertTrue(s.offer(oneHot(1), at: 0.16))
        XCTAssertEqual(s.progress, 2.0 / 3.0, accuracy: 1e-12)
        XCTAssertFalse(s.isComplete)
        XCTAssertTrue(s.offer(oneHot(2), at: 0.40))
        XCTAssertTrue(s.isComplete)
        XCTAssertEqual(s.progress, 1)
        XCTAssertFalse(s.offer(oneHot(3), at: 1.0), "séance complète")
        XCTAssertEqual(s.samples.count, 3)
    }

    func testNearDuplicateIsRefusedAndDoesNotResetTimer() {
        var s = TeachingSession(name: "clé")
        XCTAssertEqual(s.targetSamples, 12)
        XCTAssertTrue(s.offer(oneHot(0), at: 0))
        XCTAssertFalse(s.offer(oneHot(0), at: 0.5), "quasi-doublon")
        XCTAssertTrue(s.offer(oneHot(1), at: 0.6))
        XCTAssertFalse(s.offer([0, 0, 0], at: 2), "inutilisable")
        XCTAssertFalse(s.offer([1, 2], at: 3), "autre dimension")
        XCTAssertEqual(s.samples.count, 2)
    }

    func testClockGoingBackwardIsAccepted() {
        var s = TeachingSession(name: "x", targetSamples: 5, minInterval: 0.2)
        XCTAssertTrue(s.offer(oneHot(0), at: 10))
        XCTAssertTrue(s.offer(oneHot(1), at: 1))
        XCTAssertFalse(s.offer(oneHot(2), at: 1.1))
        XCTAssertFalse(s.offer(oneHot(3), at: .nan))
    }

    func testThreeSecondsAtThirtyFpsFillsTwelveSamples() {
        var s = TeachingSession(name: "objet")
        var accepted = 0
        for frame in 0..<90 {
            if s.offer(oneHot(frame), at: Double(frame) / 30) { accepted += 1 }
        }
        XCTAssertEqual(accepted, 12)
        XCTAssertTrue(s.isComplete)
    }
}

final class ReIdentificationTests: XCTestCase {

    private let box = NRect(x: 0.3, y: 0.3, width: 0.2, height: 0.2)

    private func memory(_ vectors: [[Float]], label: String? = "cup") -> TargetMemory {
        var m = TargetMemory(guess: nil, detectorLabel: label, box: box, time: 0)
        for (i, v) in vectors.enumerated() { m.remember(v, box: box, at: Double(i)) }
        return m
    }

    /// Vecteur de dimension 4 dont le cosinus avec (1,0,0,0) vaut `c`.
    private func withCosine(_ c: Float) -> [Float] {
        [c, (1 - c * c).squareRoot(), 0, 0]
    }

    func testMatchAboveThreshold() {
        let m = memory([[1, 0, 0, 0]], label: nil)
        let cands = [
            ReIDCandidate(trackID: 7, embedding: withCosine(0.5), box: box),
            ReIDCandidate(trackID: 8, embedding: withCosine(0.9), box: box),
        ]
        let r = ReIdentifier.match(m, candidates: cands)
        XCTAssertEqual(r?.candidate.trackID, 8)
        XCTAssertEqual(r?.similarity ?? 0, 0.9, accuracy: 1e-5)
    }

    func testThresholdRejects() {
        let m = memory([[1, 0, 0, 0]], label: nil)
        let cands = [ReIDCandidate(trackID: 1, embedding: withCosine(0.7), box: box)]
        XCTAssertNil(ReIdentifier.match(m, candidates: cands))
        XCTAssertNotNil(ReIdentifier.match(m, candidates: cands, minSimilarity: 0.6))
        XCTAssertNil(ReIdentifier.match(m, candidates: []))
    }

    func testSameLabelBonusLiftsOverThreshold() {
        let m = memory([[1, 0, 0, 0]], label: "cup")
        let same = [ReIDCandidate(trackID: 1, embedding: withCosine(0.76), box: box, detectorLabel: "cup")]
        let r = ReIdentifier.match(m, candidates: same)
        XCTAssertEqual(r?.similarity ?? 0, 0.79, accuracy: 1e-5)
        let unknown = [ReIDCandidate(trackID: 1, embedding: withCosine(0.76), box: box, detectorLabel: nil)]
        XCTAssertNil(ReIdentifier.match(m, candidates: unknown))
        // Proposition (« object ») = classe inconnue : ni bonus ni malus.
        let proposal = [ReIDCandidate(trackID: 1, embedding: withCosine(0.80), box: box, detectorLabel: "object")]
        XCTAssertEqual(ReIdentifier.match(m, candidates: proposal)?.similarity ?? 0, 0.80, accuracy: 1e-5)
    }

    func testDifferentLabelPenalty() {
        let m = memory([[1, 0, 0, 0]], label: "cup")
        let other = ReIDCandidate(trackID: 2, embedding: withCosine(0.82), box: box, detectorLabel: "bottle")
        XCTAssertEqual(ReIdentifier.similarity(m, other), 0.77, accuracy: 1e-5)
        XCTAssertNil(ReIdentifier.match(m, candidates: [other]))
        // Malus : un candidat moins similaire mais de même classe gagne.
        let same = ReIDCandidate(trackID: 3, embedding: withCosine(0.80), box: box, detectorLabel: "cup")
        XCTAssertEqual(ReIdentifier.match(m, candidates: [other, same])?.candidate.trackID, 3)
    }

    func testBestOverAllMemoryEmbeddings() {
        let m = memory([[1, 0, 0, 0], [0, 0, 1, 0]], label: nil)
        XCTAssertEqual(m.embeddings.count, 2)
        let c = ReIDCandidate(trackID: 4, embedding: [0, 0, 0.95, 0.31], box: box)
        let r = ReIdentifier.match(m, candidates: [c])
        XCTAssertEqual(r?.candidate.trackID, 4)
        XCTAssertGreaterThan(r?.similarity ?? 0, 0.9)
        // Vecteur inutilisable ou d'une autre dimension : jamais retenu.
        let bad = [ReIDCandidate(trackID: 5, embedding: [0, 0, 0, 0], box: box),
                   ReIDCandidate(trackID: 6, embedding: [1, 0], box: box)]
        XCTAssertNil(ReIdentifier.match(m, candidates: bad, minSimilarity: -10))
    }

    func testEmptyMemoryNeverMatches() {
        let m = TargetMemory(guess: nil, detectorLabel: "cup", box: box, time: 0)
        let c = ReIDCandidate(trackID: 1, embedding: [1, 0], box: box, detectorLabel: "cup")
        XCTAssertNil(ReIdentifier.match(m, candidates: [c], minSimilarity: -1))
    }

    func testMemoryIsCappedDiverseAndKeepsFirstView() {
        var m = TargetMemory(guess: nil, detectorLabel: nil, box: box, time: 0)
        for i in 0..<12 {
            m.remember(oneHot(i), box: NRect(x: Double(i) / 100, y: 0, width: 0.1, height: 0.1), at: Double(i))
        }
        XCTAssertEqual(m.embeddings.count, TargetMemory.capacity)
        XCTAssertEqual(m.embeddings[0], oneHot(0), "la vue de la sélection est conservée")
        XCTAssertEqual(m.embeddings.last, oneHot(11))
        XCTAssertFalse(m.embeddings.contains(oneHot(1)), "les plus anciennes (hors première) sont oubliées")
        XCTAssertEqual(m.lastSeen, 11)
        XCTAssertEqual(m.lastBox.x, 0.11, accuracy: 1e-12)

        // Quasi-doublon : pas ajouté, mais boîte et heure mises à jour.
        let before = m.embeddings
        m.remember(oneHot(11), box: box, at: 20)
        XCTAssertEqual(m.embeddings, before)
        XCTAssertEqual(m.lastSeen, 20)
        XCTAssertEqual(m.lastBox, box)
    }

    func testMemoryCodableRoundTrip() throws {
        let g = ObjectGuess(id: "mug", name: "mug", article: "un mug", category: nil, usage: nil,
                            score: 0.7, similarity: 0.2, source: .vocabulary)
        var m = TargetMemory(guess: g, detectorLabel: "cup", box: box, time: 1)
        m.remember([1, 0, 0, 0], box: box, at: 2)
        let back = try JSONDecoder().decode(TargetMemory.self, from: JSONEncoder().encode(m))
        XCTAssertEqual(back, m)
    }
}
