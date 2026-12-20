import XCTest
@testable import NexusCore

final class KnowledgeTests: XCTestCase {
    private let kb = KnowledgeBase.shared

    func testContractKeysAreSupported() {
        let required = ["cup", "bottle", "book", "phone", "laptop", "keyboard", "mouse", "glasses", "plant", "chair",
                        "pen", "scissors", "key", "watch", "headphones", "remote", "bowl", "plate", "fork", "spoon",
                        "knife", "apple", "banana", "screen", "lamp", "bag", "shoe", "clock", "toy", "food"]
        let keys = Set(kb.supportedKeys)
        for k in required {
            XCTAssertTrue(keys.contains(k), "clé manquante : \(k)")
            XCTAssertEqual(kb.fiche(for: k)?.key, k)
        }
        XCTAssertEqual(kb.supportedKeys, kb.supportedKeys.sorted())
    }

    func testFichesAreWellFormed() {
        for key in kb.supportedKeys {
            guard let f = kb.fiche(for: key) else { return XCTFail("fiche absente : \(key)") }
            XCTAssertFalse(f.name.isEmpty)
            XCTAssertFalse(f.summary.isEmpty)
            XCTAssertFalse(f.usage.isEmpty)
            XCTAssertTrue(f.withArticle.hasSuffix(f.name), "\(key) : « \(f.withArticle) » / « \(f.name) »")
        }
        // Toutes les clés d'alias renvoient vers une fiche existante.
        for key in KnowledgeBase.builtinAliases.keys {
            XCTAssertNotNil(kb.fiche(for: key), "alias vers une fiche inexistante : \(key)")
        }
        XCTAssertGreaterThanOrEqual(KnowledgeBase.builtinTranslations.count, 80)
    }

    func testFichesNeverClaimContentOrTitle() {
        let bottle = kb.fiche(for: "bottle")!
        XCTAssertTrue((bottle.summary + bottle.usage).contains("ne peux pas savoir"))
        let book = kb.fiche(for: "book")!
        XCTAssertTrue(book.summary.contains("titre"))
    }

    func testAliases() {
        let expectations: [String: String] = [
            "cup": "cup", "mug": "cup", "coffee_mug": "cup", "Coffee Mug": "cup", "ceramic_mug": "cup",
            "bottle": "bottle", "water_bottle": "bottle", "wine_bottle": "bottle",
            "book": "book", "notebook": "book",
            "cellphone": "phone", "mobile_phone": "phone", "smartphone": "phone",
            "computer_keyboard": "keyboard", "computer_mouse": "mouse",
            "eyeglasses": "glasses", "sunglasses": "glasses",
            // v0.2 : "potted plant" est une classe COCO avec sa propre fiche.
            "houseplant": "plant", "potted_plant": "potted plant",
            "wristwatch": "watch", "remote_control": "remote",
            "monitor": "screen", "television": "screen",
            // v0.2 : backpack, handbag et teddy_bear sont des classes COCO et ont leur propre fiche.
            "backpack": "backpack", "handbag": "handbag", "sneaker": "shoe", "teddy_bear": "teddy bear",
            "tote_bag": "bag", "stuffed_animal": "toy",
            "knives": "knife", "kitchen_knife": "knife", "door_key": "key", "alarm_clock": "clock",
            "forks": "fork", "spoons": "spoon",
        ]
        for (id, key) in expectations {
            XCTAssertEqual(kb.key(for: id), key, id)
            XCTAssertEqual(kb.fiche(for: id)?.key, key, id)
        }
    }

    func testUnknownAndExcludedIdentifiersFallBackCleanly() {
        XCTAssertNil(kb.fiche(for: "toilet_bowl"))
        XCTAssertNil(kb.fiche(for: "license_plate"))
        XCTAssertNil(kb.fiche(for: "keyboard_key"))
        XCTAssertNil(kb.fiche(for: "zzz_unknown_thing"))
        XCTAssertNil(kb.fiche(for: ""))
        // v0.2 : « dog » (classe COCO) a désormais une fiche ; « tree » n'a qu'une traduction.
        XCTAssertNil(kb.fiche(for: "tree"))
    }

    func testFrenchNames() {
        XCTAssertEqual(kb.frenchName(for: "cup"), "tasse")
        XCTAssertEqual(kb.frenchName(for: "coffee_mug"), "tasse")
        XCTAssertEqual(kb.frenchName(for: "dog"), "chien")
        XCTAssertEqual(kb.frenchName(for: "dogs"), "chien")
        XCTAssertEqual(kb.frenchName(for: "coffee_maker"), "cafetière")
        XCTAssertEqual(kb.frenchName(for: "water"), "eau")
        XCTAssertEqual(kb.frenchName(for: "some_weird_thing"), "some weird thing")
        XCTAssertEqual(kb.frenchNameWithArticle(for: "cup"), "une tasse")
        XCTAssertEqual(kb.frenchNameWithArticle(for: "dog"), "un chien")
        XCTAssertTrue(kb.isKnown("dog"))
        XCTAssertFalse(kb.isKnown("zzz"))
    }

    // MARK: v0.2 — classes COCO

    func testAllCocoLabelsHaveAFrenchNameAndAllObjectsHaveAFiche() {
        XCTAssertEqual(COCO.labels.count, 80)
        var withFiche = 0
        for label in COCO.labels {
            XCTAssertTrue(kb.isKnown(label), "nom français manquant : \(label)")
            XCTAssertFalse(kb.frenchName(for: label).isEmpty)
            if let f = kb.fiche(for: label) {
                withFiche += 1
                XCTAssertEqual(f.key, label, "la fiche d'une classe COCO a pour clé le nom COCO")
                XCTAssertTrue(["un ", "une ", "des "].contains { f.withArticle.hasPrefix($0) }, f.withArticle)
                XCTAssertTrue(f.withArticle.hasSuffix(f.name), f.withArticle)
                XCTAssertFalse(f.summary.isEmpty)
                XCTAssertFalse(f.usage.isEmpty)
                XCTAssertTrue(kb.isObjectLabel(label), label)
            } else {
                XCTAssertEqual(label, "person", "seule « person » n'a pas de fiche")
            }
        }
        XCTAssertEqual(withFiche, 79)
        XCTAssertEqual(KnowledgeBase.cocoFiches.count, 63)
        XCTAssertNil(kb.fiche(for: "person"))
        XCTAssertEqual(kb.frenchName(for: "person"), "personne")
    }

    func testCocoFrenchNames() {
        let expected: [String: String] = [
            "cell phone": "téléphone", "cell_phone": "téléphone", "couch": "canapé", "dining table": "table",
            "tv": "télévision", "mouse": "souris", "cup": "tasse", "bottle": "bouteille",
            "wine glass": "verre à pied", "hot dog": "hot-dog", "teddy bear": "ours en peluche",
            "hair drier": "sèche-cheveux", "sports ball": "ballon", "baseball bat": "batte de baseball",
            "potted plant": "plante en pot", "laptop": "ordinateur portable", "remote": "télécommande",
            "keyboard": "clavier", "refrigerator": "réfrigérateur", "toilet": "toilettes", "skis": "skis",
        ]
        for (label, name) in expected {
            XCTAssertEqual(kb.frenchName(for: label), name, label)
        }
        XCTAssertEqual(kb.frenchNameWithArticle(for: "toilet"), "des toilettes")
        XCTAssertEqual(kb.frenchNameWithArticle(for: "orange"), "une orange")
        XCTAssertEqual(kb.frenchNameWithArticle(for: "Hot-Dog"), "un hot-dog")
        // Synonymes du classifieur d'Apple vers les fiches COCO.
        XCTAssertEqual(kb.key(for: "sofa"), "couch")
        XCTAssertEqual(kb.key(for: "fridge"), "refrigerator")
        XCTAssertEqual(kb.key(for: "hair_dryer"), "hair drier")
        XCTAssertNil(kb.key(for: "flower_bed"))
    }

    func testCocoFichesNeverClaimContentOrBrand() {
        XCTAssertTrue(kb.fiche(for: "wine glass")!.summary.contains("ne peux pas savoir"))
        XCTAssertTrue(kb.fiche(for: "backpack")!.summary.contains("ne vois pas"))
        XCTAssertTrue(kb.fiche(for: "refrigerator")!.summary.contains("ne vois pas"))
        XCTAssertTrue(kb.fiche(for: "cell phone")!.summary.contains("marque"))
        XCTAssertTrue(kb.fiche(for: "dog")!.summary.contains("race"))
    }

    func testIsObjectLabelFiltersMaterialsScenesAndPeople() {
        for word in ["wood", "wood_processed", "structure", "textile", "indoor", "metal", "plastic", "Wood",
                     "person", "people", "adult", "sky", "", "zzz_unknown"] {
            XCTAssertFalse(kb.isObjectLabel(word), word)
        }
        for word in ["cup", "Cup", "coffee_mug", "bottle", "cell phone", "Wine Glass", "couch", "sofa", "mouse", "orange"] {
            XCTAssertTrue(kb.isObjectLabel(word), word)
        }
        XCTAssertTrue(KnowledgeBase.materialAndSceneWords.contains("wood"))
        XCTAssertFalse(KnowledgeBase.materialAndSceneWords.contains("orange"))
        XCTAssertTrue(kb.isPersonLabel("person"))
        XCTAssertTrue(kb.isPersonLabel("Women"))
        XCTAssertFalse(kb.isPersonLabel("cup"))
        XCTAssertTrue(KnowledgeBase.personReply.contains("identifier"))
    }

    // MARK: Décision de classification

    func testDecision() {
        XCTAssertEqual(ClassificationDecision.decide([]), .nothing)

        let cup = LabelScore(identifier: "cup", confidence: 0.8)
        let bowl = LabelScore(identifier: "bowl", confidence: 0.1)
        XCTAssertEqual(ClassificationDecision.decide([bowl, cup]), .confident(cup), "l'entrée est triée")

        // Marge insuffisante.
        let c40 = LabelScore(identifier: "cup", confidence: 0.40)
        let b35 = LabelScore(identifier: "bowl", confidence: 0.35)
        XCTAssertEqual(ClassificationDecision.decide([c40, b35]), .uncertain([c40, b35]))

        // Sous le seuil de confiance mais au-dessus du plancher.
        let c30 = LabelScore(identifier: "cup", confidence: 0.30)
        XCTAssertEqual(ClassificationDecision.decide([c30]), .uncertain([c30]))

        // Sous le plancher : abstention.
        XCTAssertEqual(ClassificationDecision.decide([LabelScore(identifier: "cup", confidence: 0.1)]), .nothing)

        // Au plus 3 candidats, ceux sous le plancher exclus.
        let many = [0.30, 0.28, 0.25, 0.20, 0.05].enumerated().map { LabelScore(identifier: "l\($0.offset)", confidence: $0.element) }
        guard case .uncertain(let candidates) = ClassificationDecision.decide(many) else { return XCTFail() }
        XCTAssertEqual(candidates.map(\.identifier), ["l0", "l1", "l2"])

        // Valeurs non finies ignorées.
        XCTAssertEqual(ClassificationDecision.decide([LabelScore(identifier: "x", confidence: .nan)]), .nothing)

        // Seuils personnalisés.
        XCTAssertEqual(ClassificationDecision.decide([c40, b35], minConfidence: 0.3, minMargin: 0.01), .confident(c40))
    }
}
