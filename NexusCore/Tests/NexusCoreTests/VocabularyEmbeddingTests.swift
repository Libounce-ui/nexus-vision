import XCTest
@testable import NexusCore

/// Petit vocabulaire de test (dimension 4, vecteurs texte orthogonaux).
enum TinyVocab {
    static let json = """
    { "version": 1,
      "entries": [
        { "id": "cup", "fr": "tasse", "frArticle": "une tasse", "en": ["cup"],
          "category": "Cuisine et vaisselle", "usage": "Sert à boire des boissons.", "coco": "cup" },
        { "id": "mug", "fr": "mug", "frArticle": "un mug", "en": ["mug", "coffee mug"],
          "category": "Cuisine et vaisselle", "usage": "Sert à boire des boissons chaudes ; plus grand qu'une tasse.",
          "coco": "cup", "lvis": "mug" },
        { "id": "bottle", "fr": "bouteille", "frArticle": "une bouteille", "en": ["bottle"],
          "category": "Cuisine et vaisselle", "usage": "Contient un liquide.", "coco": "bottle" },
        { "id": "stapler", "fr": "agrafeuse", "frArticle": "une agrafeuse", "en": ["stapler"],
          "category": "Bureau et papeterie", "usage": "Sert à agrafer des feuilles." }
      ] }
    """

    static let rows: [[Float]] = [
        [1, 0, 0, 0],
        [0, 1, 0, 0],
        [0, 0, 1, 0],
        [0, 0, 0, 1],
    ]

    static func vocabulary() -> Vocabulary {
        // swiftlint:disable:next force_try
        try! Vocabulary.load(from: Data(json.utf8))
    }

    static func matrix() -> EmbeddingMatrix {
        EmbeddingMatrix(rowVectors: rows)
    }

    static func classifier(_ configure: (inout OpenVocabConfig) -> Void = { _ in }) -> OpenVocabClassifier {
        var config = OpenVocabConfig()
        configure(&config)
        return OpenVocabClassifier(vocabulary: vocabulary(), text: matrix(), config: config)
    }
}

final class VocabularyTests: XCTestCase {

    func testLoadInlineJSON() throws {
        let v = try Vocabulary.load(from: Data(TinyVocab.json.utf8))
        XCTAssertEqual(v.count, 4)
        XCTAssertEqual(v.entries[1].id, "mug")
        XCTAssertEqual(v.entries[1].en, ["mug", "coffee mug"])
        XCTAssertEqual(v.entries[1].lvis, "mug")
        XCTAssertEqual(v.entries[1].coco, "cup")
        XCTAssertNil(v.entries[3].coco)
        XCTAssertNil(v.entries[3].lvis)
        XCTAssertEqual(v.index(of: "bottle"), 2)
        XCTAssertNil(v.index(of: "chair"))
        XCTAssertEqual(v.entry(id: "stapler")?.fr, "agrafeuse")
        XCTAssertNil(v.entry(id: "nope"))
    }

    func testEntryForCOCO() {
        let entries = [
            VocabularyEntry(id: "cell_phone", fr: "téléphone", frArticle: "un téléphone", en: ["cell phone"],
                            category: "Électronique", usage: "Sert à appeler.", coco: "cell phone"),
            VocabularyEntry(id: "smartphone", fr: "smartphone", frArticle: "un smartphone", en: ["smartphone"],
                            category: "Électronique", usage: "Sert à appeler.", coco: "cell phone"),
            VocabularyEntry(id: "mug", fr: "mug", frArticle: "un mug", en: ["mug"],
                            category: "Cuisine et vaisselle", usage: "", coco: "cup"),
        ]
        let v = Vocabulary(entries: entries)
        XCTAssertEqual(v.entry(forCOCO: "cell phone")?.id, "cell_phone")
        XCTAssertEqual(v.entry(forCOCO: "Cell-Phone")?.id, "cell_phone")
        XCTAssertEqual(v.index(forCOCO: "cell phone"), 0)
        // Pas d'entrée dont l'id est « cup » : repli sur la première entrée dont coco == "cup".
        XCTAssertEqual(v.entry(forCOCO: "cup")?.id, "mug")
        XCTAssertNil(v.entry(forCOCO: "person"))
        XCTAssertNil(v.entry(forCOCO: "bicycle"))
        XCTAssertNil(v.entry(forCOCO: ""))
    }

    func testTolerantDecodingAndRoundTrip() throws {
        let json = #"{"entries":[{"id":"spatula","fr":"spatule"}]}"#
        let v = try Vocabulary.load(from: Data(json.utf8))
        let e = try XCTUnwrap(v.entries.first)
        XCTAssertEqual(e.frArticle, "spatule")
        XCTAssertEqual(e.en, ["spatula"])
        XCTAssertEqual(e.category, "Divers")
        XCTAssertEqual(e.usage, "")
        XCTAssertNil(e.coco)

        let data = try JSONEncoder().encode(TinyVocab.vocabulary().entries)
        let back = try JSONDecoder().decode([VocabularyEntry].self, from: data)
        XCTAssertEqual(back, TinyVocab.vocabulary().entries)
    }

    func testInvalidJSONThrows() {
        XCTAssertThrowsError(try Vocabulary.load(from: Data("{".utf8)))
        XCTAssertThrowsError(try Vocabulary.load(from: Data(#"{"entries":[{"fr":"x"}]}"#.utf8)))
    }

    func testDuplicateIDsFirstWins() {
        let a = VocabularyEntry(id: "x", fr: "a", frArticle: "un a", en: ["a"], category: "Divers", usage: "")
        let b = VocabularyEntry(id: "x", fr: "b", frArticle: "un b", en: ["b"], category: "Divers", usage: "")
        let v = Vocabulary(entries: [a, b])
        XCTAssertEqual(v.entry(id: "x")?.fr, "a")
        XCTAssertEqual(v.index(of: "x"), 0)
    }
}

final class HalfFloatTests: XCTestCase {

    private func bits(_ values: [UInt16]) -> Data {
        var bytes: [UInt8] = []
        for v in values {
            bytes.append(UInt8(v & 0xFF))
            bytes.append(UInt8(v >> 8))
        }
        return Data(bytes)
    }

    func testNormalValues() {
        let v = HalfFloat.decode(bits([0x3C00, 0xC000, 0x3800, 0x7BFF, 0x0400, 0x3555]))
        XCTAssertEqual(v.count, 6)
        XCTAssertEqual(v[0], 1)
        XCTAssertEqual(v[1], -2)
        XCTAssertEqual(v[2], 0.5)
        XCTAssertEqual(v[3], 65504)
        XCTAssertEqual(v[4], Float(6.103515625e-05))      // plus petit normal 2^-14
        XCTAssertEqual(v[5], 0.33325195, accuracy: 1e-7)
    }

    func testSignedZeros() {
        let v = HalfFloat.decode(bits([0x0000, 0x8000]))
        XCTAssertEqual(v[0], 0)
        XCTAssertEqual(v[1], 0)
        XCTAssertEqual(v[0].sign, .plus)
        XCTAssertEqual(v[1].sign, .minus)
    }

    func testSubnormals() {
        let v = HalfFloat.decode(bits([0x0001, 0x03FF, 0x8001, 0x0200]))
        XCTAssertEqual(v[0], Float(5.9604645e-08))           // 2^-24
        XCTAssertEqual(v[0], Float(1) / Float(16_777_216))
        XCTAssertEqual(v[1], Float(1023) / Float(16_777_216)) // plus grand sous-normal
        XCTAssertEqual(v[2], -Float(1) / Float(16_777_216))
        XCTAssertEqual(v[3], Float(512) / Float(16_777_216))
    }

    func testInfinityAndNaN() {
        let v = HalfFloat.decode(bits([0x7C00, 0xFC00, 0x7E00, 0xFE01]))
        XCTAssertEqual(v[0], .infinity)
        XCTAssertEqual(v[1], -.infinity)
        XCTAssertTrue(v[2].isNaN)
        XCTAssertTrue(v[3].isNaN)
    }

    func testOddByteAndEmptyAndSlice() {
        XCTAssertEqual(HalfFloat.decode(Data()), [])
        XCTAssertEqual(HalfFloat.decode(Data([0x00])), [])
        var d = bits([0x3C00])
        d.append(0x7F)
        XCTAssertEqual(HalfFloat.decode(d), [1])
        // Tranche de Data dont l'indice de départ n'est pas 0.
        let big = bits([0x0000, 0x3C00, 0xC000])
        let slice = big[2..<6]
        XCTAssertEqual(HalfFloat.decode(slice), [1, -2])
    }

    func testEncodeRoundTrip() {
        let values: [Float] = [0, -0.0, 1, -2, 0.5, 65504, 6.103515625e-05, 5.9604645e-08, .infinity, -.infinity,
                               0.1, -0.7071, 3.14159]
        let back = HalfFloat.decode(HalfFloat.encode(values))
        XCTAssertEqual(back.count, values.count)
        for (a, b) in zip(values, back) {
            if a.isInfinite {
                XCTAssertEqual(a, b)
            } else {
                XCTAssertEqual(a, b, accuracy: max(1e-7, abs(a) * 1e-3), "\(a)")
            }
        }
        XCTAssertEqual(HalfFloat.fromFloat(1), 0x3C00)
        XCTAssertEqual(HalfFloat.fromFloat(-2), 0xC000)
        XCTAssertEqual(HalfFloat.fromFloat(1e6), 0x7C00)       // débordement → +∞
        XCTAssertEqual(HalfFloat.fromFloat(1e-10), 0x0000)     // sous le plus petit sous-normal → 0
        XCTAssertEqual(HalfFloat.fromFloat(Float(1) / Float(16_777_216)), 0x0001)
        XCTAssertTrue(HalfFloat.toFloat(HalfFloat.fromFloat(.nan)).isNaN)
    }

    func testEveryFiniteHalfRoundTrips() {
        // Chaque motif fini décodé puis réencodé redonne le même motif.
        var mismatches = 0
        for h in UInt16(0)...UInt16(0xFFFF) {
            let exponent = (h >> 10) & 0x1F
            guard exponent != 0x1F else { continue }
            if HalfFloat.fromFloat(HalfFloat.toFloat(h)) != h { mismatches += 1 }
        }
        XCTAssertEqual(mismatches, 0)
    }
}

final class EmbeddingMathTests: XCTestCase {

    func testNormalizedAndDot() {
        let n = EmbeddingMath.normalized([3, 4])
        XCTAssertEqual(n[0], 0.6, accuracy: 1e-6)
        XCTAssertEqual(n[1], 0.8, accuracy: 1e-6)
        XCTAssertEqual(EmbeddingMath.dot(n, n), 1, accuracy: 1e-6)
        XCTAssertEqual(EmbeddingMath.normalized([0, 0]), [0, 0])
        XCTAssertEqual(EmbeddingMath.normalized([]), [])
        XCTAssertEqual(EmbeddingMath.dot([1, 2, 3], [4, 5]), 14)
        XCTAssertEqual(EmbeddingMath.dot([], [1]), 0)
        XCTAssertEqual(EmbeddingMath.cosine([2, 0], [5, 5]), Float(0.5).squareRoot(), accuracy: 1e-6)
        XCTAssertEqual(EmbeddingMath.cosine([1, 0], [0, 0]), 0)
        XCTAssertFalse(EmbeddingMath.isUsable([0, 0]))
        XCTAssertFalse(EmbeddingMath.isUsable([1, .nan]))
        XCTAssertFalse(EmbeddingMath.isUsable([]))
        XCTAssertTrue(EmbeddingMath.isUsable([0, 1]))
    }

    func testAppendDiverse() {
        var samples: [[Float]] = []
        let added = EmbeddingMath.appendDiverse([[1, 0], [2, 0], [1, 0.01], [0, 1], [1, 1], [0, 0], [1, 2, 3]],
                                                to: &samples, cap: 10)
        // [2,0] et [1,0.01] sont quasi identiques à [1,0] ; [0,0] inutilisable ; [1,2,3] autre dimension.
        XCTAssertEqual(added, 3)
        XCTAssertEqual(samples.count, 3)
        var capped: [[Float]] = []
        EmbeddingMath.appendDiverse([[1, 0, 0], [0, 1, 0], [0, 0, 1]], to: &capped, cap: 2)
        XCTAssertEqual(capped.count, 2)
    }

    func testMatrixSimilarities() {
        let m = EmbeddingMatrix(rows: 3, dim: 2, values: [1, 0, 0, 1, 0.6, 0.8])
        XCTAssertEqual(m.rows, 3)
        XCTAssertEqual(m.dim, 2)
        let s = m.similarities(to: [0.6, 0.8])
        XCTAssertEqual(s.count, 3)
        XCTAssertEqual(s[0], 0.6, accuracy: 1e-6)
        XCTAssertEqual(s[1], 0.8, accuracy: 1e-6)
        XCTAssertEqual(s[2], 1.0, accuracy: 1e-6)
        XCTAssertEqual(m.row(2), [0.6, 0.8])
        XCTAssertEqual(m.row(3), [])
        XCTAssertEqual(m.row(-1), [])
        // Requête plus courte : produit sur les valeurs disponibles.
        XCTAssertEqual(m.similarities(to: [1]), [1, 0, 0.6])
        XCTAssertEqual(m.similarities(to: []), [0, 0, 0])
    }

    func testMatrixTruncatesIncompleteRows() {
        let m = EmbeddingMatrix(rows: 5, dim: 2, values: [1, 2, 3, 4, 5])
        XCTAssertEqual(m.rows, 2)
        XCTAssertEqual(m.values, [1, 2, 3, 4])
        let z = EmbeddingMatrix(rows: 2, dim: 0, values: [1, 2])
        XCTAssertEqual(z.rows, 0)
        XCTAssertEqual(z.similarities(to: [1]), [])
        let r = EmbeddingMatrix(rowVectors: [[1, 0], [0, 1, 2], [0, 1]])
        XCTAssertEqual(r.rows, 2)
        XCTAssertEqual(r.values, [1, 0, 0, 1])
    }

    func testMatrixFromHalfData() {
        let values: [Float] = [1, 0, 0, 0, 0, 0.5, 0.5, 0]
        let m = EmbeddingMatrix(halfData: HalfFloat.encode(values), dim: 4)
        XCTAssertEqual(m?.rows, 2)
        XCTAssertEqual(m?.values, values)
        XCTAssertNil(EmbeddingMatrix(halfData: HalfFloat.encode([1, 2, 3]), dim: 4))   // 6 octets, pas multiple de 8
        XCTAssertNil(EmbeddingMatrix(halfData: Data(), dim: 4))
        XCTAssertNil(EmbeddingMatrix(halfData: HalfFloat.encode(values), dim: 0))
    }
}
