import XCTest
@testable import NexusCore

final class CommandParserTests: XCTestCase {
    private let parser = CommandParser()

    private func assertDuration(_ text: String, _ expected: Double?, file: StaticString = #filePath, line: UInt = #line) {
        let d = parser.parseDuration(text)
        if let expected = expected {
            guard let d = d else { return XCTFail("« \(text) » : aucune durée trouvée, attendu \(expected)", file: file, line: line) }
            XCTAssertEqual(d, expected, accuracy: 1e-9, "« \(text) »", file: file, line: line)
        } else {
            XCTAssertNil(d, "« \(text) » ne devrait pas donner de durée", file: file, line: line)
        }
    }

    private func assertCommand(_ text: String, _ expected: Command, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(parser.parse(text), expected, "« \(text) »", file: file, line: line)
    }

    // MARK: Normalisation

    func testNormalize() {
        XCTAssertEqual(CommandParser.normalize("  Qu’EST-ce   que C’est ?! "), "qu'est-ce que c'est")
        XCTAssertEqual(CommandParser.normalize("Éléphant À l'œil"), "elephant a l'oeil")
        XCTAssertEqual(CommandParser.normalize("Ça sert à quoi ?"), "ca sert a quoi")
        XCTAssertEqual(CommandParser.normalize("1,5 min, merci."), "1.5 min merci")
        XCTAssertEqual(CommandParser.normalize("«Bonjour»\ttoi\n"), "bonjour toi")
        XCTAssertEqual(CommandParser.normalize(""), "")
        // Forme décomposée (e + accent combinant) traitée comme la forme composée.
        XCTAssertEqual(CommandParser.normalize("e\u{0301}te\u{0301}"), "ete")
    }

    func testTokens() {
        XCTAssertEqual(CommandParser.tokens("1h30"), ["1", "h", "30"])
        XCTAssertEqual(CommandParser.tokens("5min"), ["5", "min"])
        XCTAssertEqual(CommandParser.tokens("qu'est-ce que c'est"), ["qu", "est", "ce", "que", "c", "est"])
        XCTAssertEqual(CommandParser.tokens("minuteur de -5 min"), ["minuteur", "de", "moins", "5", "min"])
        XCTAssertEqual(CommandParser.tokens("1.5min"), ["1.5", "min"])
    }

    // MARK: Durées (cas du contrat et au-delà)

    func testContractDurations() {
        assertDuration("5 min", 300)
        assertDuration("cinq minutes", 300)
        assertDuration("1 h 30", 5400)
        assertDuration("2 min 30 s", 150)
        assertDuration("90 secondes", 90)
        assertDuration("une minute et demie", 90)
        assertDuration("une demi-heure", 1800)
        assertDuration("5min", 300)
    }

    func testMoreDurations() {
        assertDuration("1h30", 5400)
        assertDuration("2 min 30", 150)
        assertDuration("90 s", 90)
        assertDuration("1 minute et 30 secondes", 90)
        assertDuration("1,5 minute", 90)
        assertDuration("une heure", 3600)
        assertDuration("une heure et demie", 5400)
        assertDuration("demi-heure", 1800)
        assertDuration("un quart d'heure", 900)
        assertDuration("trois quarts d’heure", 2700)
        assertDuration("deux heures et quart", 8100)
        assertDuration("quarante-cinq secondes", 45)
        assertDuration("vingt et une minutes", 1260)
        assertDuration("dix-sept secondes", 17)
        assertDuration("soixante minutes", 3600)
        assertDuration("soixante-dix secondes", 70)
        assertDuration("quatre-vingt-dix secondes", 90)
        assertDuration("cent vingt secondes", 120)
        assertDuration("Lance un minuteur de cinq minutes", 300)
        assertDuration("0 minute", 0)
        assertDuration("zéro seconde", 0)
        assertDuration("-5 minutes", -300)
        assertDuration("moins cinq minutes", -300)
    }

    func testNoDuration() {
        assertDuration("", nil)
        assertDuration("bonjour", nil)
        assertDuration("lance un minuteur", nil)
        assertDuration("quelle heure est-il", nil)
        assertDuration("cinq", nil)
    }

    // MARK: Minuteur

    func testTimerCommands() {
        assertCommand("Lance un minuteur de cinq minutes", .startTimer(seconds: 300))
        assertCommand("Lance un minuteur de cinq minutes.", .startTimer(seconds: 300))
        assertCommand("minuteur 5 min", .startTimer(seconds: 300))
        assertCommand("5 min", .startTimer(seconds: 300))
        assertCommand("Mets un minuteur d’une demi-heure", .startTimer(seconds: 1800))
        assertCommand("rappelle-moi dans 10 minutes", .startTimer(seconds: 600))
        assertCommand("minuteur 1h30", .startTimer(seconds: 5400))
        assertCommand("minuteur de 10", .startTimer(seconds: 600))
    }

    func testTimerPriorities() {
        assertCommand("annule le minuteur", .cancelTimer)
        assertCommand("Annule", .cancelTimer)
        assertCommand("stop minuteur", .cancelTimer)
        assertCommand("arrête le minuteur", .cancelTimer)
        assertCommand("lance un minuteur", .timerMissingDuration)
        assertCommand("mets un minuteur", .timerMissingDuration)
        assertCommand("minuteur de 0 minute", .invalidDuration)
        assertCommand("minuteur de -5 minutes", .invalidDuration)
        assertCommand("minuteur de 25 heures", .invalidDuration)
        assertCommand("minuteur de 0", .invalidDuration)
        assertCommand("combien de temps reste-t-il ?", .timerStatus)
        assertCommand("Temps restant", .timerStatus)
        assertCommand("il reste combien sur le minuteur ?", .timerStatus)
        assertCommand("le minuteur ?", .timerStatus)
    }

    // MARK: Autres intentions

    func testObjectQuestions() {
        assertCommand("Qu’est-ce que c’est ?", .whatIsIt)
        assertCommand("qu'est-ce que c'est", .whatIsIt)
        assertCommand("C'est quoi ?", .whatIsIt)
        assertCommand("Quoi ?", .whatIsIt)
        assertCommand("Identifie", .whatIsIt)
        assertCommand("c'est quoi ce truc", .whatIsIt)
        assertCommand("À quoi ça sert ?", .whatIsItFor)
        assertCommand("ça sert à quoi", .whatIsItFor)
        assertCommand("Utilité ?", .whatIsItFor)
    }

    func testConfirmDeny() {
        for t in ["oui", "OK", "Oui, vas-y !", "vas-y", "confirme", "d'accord", "ok merci"] {
            assertCommand(t, .confirm)
        }
        for t in ["non", "Non merci", "laisse", "laisse tomber", "nan", "non, laisse le minuteur", "garde l'ancien minuteur"] {
            assertCommand(t, .deny)
        }
        assertCommand("oui, remplace le minuteur", .confirm)
        // Un « non » suivi d'une vraie demande reste une demande.
        assertCommand("non, lance un minuteur de 3 minutes", .startTimer(seconds: 180))
    }

    func testSelectionAnalysisSceneHelp() {
        assertCommand("Efface", .clearSelection)
        assertCommand("oublie", .clearSelection)
        assertCommand("désélectionne", .clearSelection)
        assertCommand("reset", .clearSelection)
        assertCommand("annule la sélection", .clearSelection)

        assertCommand("pause", .pauseAnalysis)
        assertCommand("Arrête l'analyse", .pauseAnalysis)
        assertCommand("reprends", .resumeAnalysis)
        assertCommand("relance l'analyse", .resumeAnalysis)

        assertCommand("Que vois-tu ?", .describeScene)
        assertCommand("qu'est-ce que tu vois", .describeScene)
        assertCommand("décris la scène", .describeScene)
        assertCommand("combien de mains ?", .describeScene)

        assertCommand("aide", .help)
        assertCommand("Que sais-tu faire ?", .help)
        assertCommand("Qu'est-ce que tu sais faire ?", .help)
    }

    func testUnknown() {
        assertCommand("", .unknown(""))
        assertCommand("   ", .unknown(""))
        assertCommand("blablabla", .unknown("blablabla"))
        assertCommand("  Quelle est la météo ?  ", .unknown("Quelle est la météo ?"))
        assertCommand("mets le minuteur en pause", .unknown("mets le minuteur en pause"))
    }

    func testDeterministic() {
        // Même texte → même commande (aucun état interne).
        for _ in 0..<3 {
            assertCommand("Lance un minuteur de cinq minutes", .startTimer(seconds: 300))
        }
    }
}
