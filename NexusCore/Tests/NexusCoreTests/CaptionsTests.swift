import XCTest
@testable import NexusCore

final class CaptionTranscriptTests: XCTestCase {

    func testCommitMergesShortPausesAndSplitsOnLongPause() {
        var t = CaptionTranscript(config: CaptionConfig(pauseThreshold: 1.2))
        let a = t.commit("Bonjour à tous,", start: 0, end: 1.5)
        let b = t.commit("on commence.", start: 2.0, end: 3.0)       // silence 0,5 s → même réplique
        XCTAssertEqual(a, b)
        XCTAssertEqual(t.lines.count, 1)
        XCTAssertEqual(t.lines[0].text, "Bonjour à tous, on commence.")
        XCTAssertEqual(t.lines[0].end, 3.0, accuracy: 1e-9)
        XCTAssertEqual(t.lines[0].wordCount, 5)

        let c = t.commit("Deuxième réplique.", start: 4.5, end: 5.5)   // silence 1,5 s → nouvelle réplique
        XCTAssertNotEqual(c, a)
        XCTAssertEqual(t.lines.count, 2)
        XCTAssertEqual(t.lines[1].text, "Deuxième réplique.")
    }

    func testSplitOnMaxWordsAndMaxDuration() {
        var t = CaptionTranscript(config: CaptionConfig(pauseThreshold: 1.2, maxLineDuration: 10, maxLineWords: 6))
        t.commit("un deux trois quatre", start: 0, end: 1)
        t.commit("cinq six sept", start: 1.2, end: 2)      // 7 mots > 6 → nouvelle réplique
        XCTAssertEqual(t.lines.count, 2)

        var d = CaptionTranscript(config: CaptionConfig(pauseThreshold: 1.2, maxLineDuration: 10, maxLineWords: 100))
        d.commit("début", start: 0, end: 9)
        d.commit("suite", start: 9.5, end: 11)              // la réplique durerait 11 s > 10 → nouvelle
        XCTAssertEqual(d.lines.count, 2)
    }

    func testEmptyCommitIgnoredAndWhitespaceCleaned() {
        var t = CaptionTranscript()
        XCTAssertNil(t.commit("   \n ", start: 0, end: 1))
        XCTAssertTrue(t.isEmpty)
        t.commit("  bonjour   le    monde ", start: 0, end: 1)
        XCTAssertEqual(t.lines.first?.text, "bonjour le monde")
    }

    func testNonFiniteTimesAreSanitized() {
        var t = CaptionTranscript()
        t.commit("premier", start: 0, end: 2)
        t.commit("second", start: .nan, end: .infinity)
        XCTAssertTrue(t.lines.allSatisfy { $0.start.isFinite && $0.end.isFinite })
        XCTAssertGreaterThanOrEqual(t.lines.last?.end ?? -1, t.lines.last?.start ?? 0)
    }

    func testVolatileContinuesLastLineOrOpensNewLineWithFutureID() {
        var t = CaptionTranscript(config: CaptionConfig(pauseThreshold: 1.2))
        let id = t.commit("Bonjour", start: 0, end: 1)
        t.setVolatile("tout le monde", start: 1.3, end: 2)
        var shown = t.displayLines(limit: 3)
        XCTAssertEqual(shown.count, 1)
        XCTAssertEqual(shown[0].id, id)
        XCTAssertEqual(shown[0].finalText, "Bonjour")
        XCTAssertEqual(shown[0].volatileText, "tout le monde")
        XCTAssertEqual(shown[0].text, "Bonjour tout le monde")

        // Traîne après une longue pause : nouvelle ligne, avec l'identifiant de la future réplique.
        t.setVolatile("Autre sujet", start: 5, end: 6)
        shown = t.displayLines(limit: 3)
        XCTAssertEqual(shown.count, 2)
        let futureID = shown[1].id
        XCTAssertEqual(shown[1].finalText, "")
        XCTAssertEqual(shown[1].volatileText, "Autre sujet")
        let committed = t.commit("Autre sujet.", start: 5, end: 6.2)
        XCTAssertEqual(committed, futureID, "pas de saut visuel quand la traîne est finalisée")
        XCTAssertNil(t.volatile, "la traîne qui chevauche le texte finalisé est retirée")
    }

    func testCommitKeepsLaterVolatile() {
        var t = CaptionTranscript()
        t.setVolatile("plus tard", start: 10, end: 11)
        t.commit("avant", start: 2, end: 3)
        XCTAssertEqual(t.volatile?.text, "plus tard")
        t.setVolatile("", start: 0, end: 0)
        XCTAssertNil(t.volatile)
    }

    func testDisplayLimitAndRevision() {
        var t = CaptionTranscript(config: CaptionConfig(pauseThreshold: 0.5))
        let r0 = t.revision
        for i in 0..<5 { t.commit("ligne \(i)", start: Double(i) * 2, end: Double(i) * 2 + 1) }
        XCTAssertGreaterThan(t.revision, r0)
        let shown = t.displayLines(limit: 2)
        XCTAssertEqual(shown.map(\.finalText), ["ligne 3", "ligne 4"])
        XCTAssertTrue(t.displayLines(limit: 0).isEmpty)
    }

    func testMemoryBoundsByCountAndAge() {
        var t = CaptionTranscript(config: CaptionConfig(pauseThreshold: 0.5, maxLines: 3, maxAge: 1000))
        for i in 0..<6 { t.commit("l\(i) mot", start: Double(i) * 10, end: Double(i) * 10 + 1) }
        XCTAssertEqual(t.lines.count, 3)
        XCTAssertEqual(t.lines.first?.text, "l3 mot")
        XCTAssertEqual(t.droppedLineCount, 3)

        var a = CaptionTranscript(config: CaptionConfig(pauseThreshold: 0.5, maxLines: 100, maxAge: 60))
        a.commit("ancien", start: 0, end: 1)
        a.commit("récent", start: 100, end: 101)
        XCTAssertEqual(a.lines.map(\.text), ["récent"])

        // clear() vide tout mais les identifiants ne sont jamais réutilisés.
        let lastID = a.lines.last?.id ?? 0
        a.clear()
        XCTAssertTrue(a.isEmpty)
        XCTAssertEqual(a.droppedLineCount, 0)
        let newID = a.commit("après", start: 0, end: 1) ?? 0
        XCTAssertGreaterThan(newID, lastID)
    }

    func testStatsAndWordsPerMinute() {
        var t = CaptionTranscript(config: CaptionConfig(pauseThreshold: 0.5))
        XCTAssertEqual(t.stats(), .empty)
        t.commit("un deux trois quatre cinq six sept huit neuf dix", start: 0, end: 5)
        t.commit("onze douze trois quatre cinq six sept huit neuf vingt", start: 10, end: 15)
        let s = t.stats()
        XCTAssertEqual(s.lineCount, 2)
        XCTAssertEqual(s.wordCount, 20)
        XCTAssertEqual(s.span, 15, accuracy: 1e-9)
        XCTAssertEqual(s.speakingTime, 10, accuracy: 1e-9)
        XCTAssertEqual(s.wordsPerMinute ?? 0, 120, accuracy: 1e-9)

        let short = CaptionStats(lineCount: 1, wordCount: 3, span: 2, speakingTime: 2)
        XCTAssertNil(short.wordsPerMinute, "trop court pour un débit")
    }

    func testTimestampFormat() {
        XCTAssertEqual(CaptionTranscript.timestamp(0), "0:00")
        XCTAssertEqual(CaptionTranscript.timestamp(5.9), "0:05")
        XCTAssertEqual(CaptionTranscript.timestamp(754), "12:34")
        XCTAssertEqual(CaptionTranscript.timestamp(3723), "1:02:03")
        XCTAssertEqual(CaptionTranscript.timestamp(-3), "0:00")
        XCTAssertEqual(CaptionTranscript.timestamp(.nan), "0:00")
    }

    func testSearchIgnoresAccentsAndCase() {
        var t = CaptionTranscript(config: CaptionConfig(pauseThreshold: 0.5))
        t.commit("La Réunion commence", start: 0, end: 1)
        t.commit("autre chose", start: 5, end: 6)
        XCTAssertEqual(t.search("reunion").map(\.text), ["La Réunion commence"])
        XCTAssertEqual(t.search("RÉUNION").count, 1)
        XCTAssertEqual(t.search("  ").count, 2)
        XCTAssertTrue(t.search("absent").isEmpty)
    }

    func testPlainTextExport() {
        var t = CaptionTranscript(config: CaptionConfig(pauseThreshold: 0.5))
        t.commit("Bonjour.", start: 0, end: 1)
        t.commit("Au revoir.", start: 65, end: 66)
        t.setVolatile("en cours", start: 70, end: 71)
        XCTAssertEqual(t.plainText(), "[0:00] Bonjour.\n[1:05] Au revoir.")
        XCTAssertEqual(t.plainText(timestamps: false), "Bonjour.\nAu revoir.")
        XCTAssertTrue(t.plainText(includeVolatile: true).hasSuffix("[1:10] en cours (en cours)"))
    }

    func testTextHelpers() {
        XCTAssertEqual(CaptionText.fold("Évènement ÀÉÎ l’œuf"), "evenement aei l'oeuf")
        XCTAssertEqual(CaptionText.wordCount("Bonjour, à tous ! — 3 fois"), 5)
        XCTAssertTrue(CaptionText.contains("Bon, il faut le faire.", phrase: "il faut"))
        XCTAssertFalse(CaptionText.contains("C'est un faux-semblant", phrase: "faut"))
        XCTAssertEqual(CaptionText.join("", "b"), "b")
        XCTAssertEqual(CaptionText.join("a", "b"), "a b")
    }
}

final class CaptionAnalyzerTests: XCTestCase {

    func testSentenceSplitting() {
        let s = CaptionAnalyzer.sentences(in: "Bonjour. Ça va ?! Oui… il fait 3.5 degrés")
        XCTAssertEqual(s, ["Bonjour.", "Ça va ?!", "Oui…", "il fait 3.5 degrés"])
        XCTAssertTrue(CaptionAnalyzer.sentences(in: " . ? ").isEmpty)
    }

    func testQuestionDetection() {
        XCTAssertTrue(CaptionAnalyzer.isQuestion("On part à quelle heure ?"))
        XCTAssertTrue(CaptionAnalyzer.isQuestion("Est-ce que tu as reçu le fichier"))
        XCTAssertTrue(CaptionAnalyzer.isQuestion("Pouvez-vous envoyer le rapport"))
        XCTAssertTrue(CaptionAnalyzer.isQuestion("A-t-il terminé"))
        XCTAssertTrue(CaptionAnalyzer.isQuestion("Pourquoi le test échoue"))
        XCTAssertTrue(CaptionAnalyzer.isQuestion("Où est la salle"))
        XCTAssertTrue(CaptionAnalyzer.isQuestion("C'est quoi le problème."))
        XCTAssertFalse(CaptionAnalyzer.isQuestion("Quand on aura fini, on part."))
        XCTAssertFalse(CaptionAnalyzer.isQuestion("Ou bien on attend demain"))
        XCTAssertFalse(CaptionAnalyzer.isQuestion("Rendez-vous demain"))
        XCTAssertFalse(CaptionAnalyzer.isQuestion("Le test passe."))
        XCTAssertFalse(CaptionAnalyzer.isQuestion(""))
    }

    func testActionAndDecisionDetection() {
        XCTAssertEqual(CaptionAnalyzer.actionKind("Il faut corriger le contour."), .action)
        XCTAssertEqual(CaptionAnalyzer.actionKind("D'accord, je m'en occupe."), .action)
        XCTAssertEqual(CaptionAnalyzer.actionKind("N'oubliez pas les mesures."), .action)
        XCTAssertEqual(CaptionAnalyzer.actionKind("On a décidé de tout garder en local."), .decision)
        XCTAssertEqual(CaptionAnalyzer.actionKind("C'est validé, on part sur cette version."), .decision)
        XCTAssertNil(CaptionAnalyzer.actionKind("Il fait beau aujourd'hui."))
        XCTAssertNil(CaptionAnalyzer.actionKind("C'est un faux problème."), "« faut » ne doit pas matcher « faux »")
    }

    func testTimeExpressions() {
        XCTAssertEqual(CaptionAnalyzer.timeExpressions(in: "On se voit jeudi prochain à 14h30."),
                       ["jeudi prochain", "14h30"])
        XCTAssertEqual(CaptionAnalyzer.timeExpressions(in: "Envoie-le demain matin ou après-demain"),
                       ["demain matin", "après-demain"])
        XCTAssertEqual(CaptionAnalyzer.timeExpressions(in: "Livraison le 3 mars, réunion à 9 h"),
                       ["le 3 mars", "9 h"])
        XCTAssertEqual(CaptionAnalyzer.timeExpressions(in: "cet après-midi"), ["cet après-midi"])
        XCTAssertEqual(CaptionAnalyzer.timeExpressions(in: "dans deux semaines, vers 10:15"),
                       ["dans deux semaines", "10:15"])
        XCTAssertTrue(CaptionAnalyzer.timeExpressions(in: "Il y a 3 habitants et l'après-midi est calme").isEmpty)
    }

    func testKeywordsSkipStopWordsAndElisions() {
        let k = CaptionAnalyzer.keywords(in: [
            "Le contour de l'objet est flou.",
            "Il faut que le contour suive l'objet.",
            "Est-ce que le contour bouge ? Euh, oui.",
        ], limit: 5, minCount: 2)
        XCTAssertEqual(k.first, CaptionKeyword(word: "contour", count: 3))
        XCTAssertEqual(k.map(\.word), ["contour", "objet"])
        XCTAssertFalse(k.contains { ["euh", "est-ce", "que", "le"].contains($0.word) })
    }

    func testAnalyzeDemoScript() {
        var t = CaptionTranscript()
        for line in CaptionDemo.script {
            t.commit(line.text, start: line.offset, end: line.offset + line.duration)
        }
        let summary = CaptionAnalyzer.analyze(t.lines)
        XCTAssertFalse(summary.isEmpty)
        XCTAssertEqual(summary.stats.lineCount, t.lines.count)
        XCTAssertGreaterThanOrEqual(summary.questions.count, 2)
        XCTAssertGreaterThanOrEqual(summary.actions.filter { $0.kind == .action }.count, 3)
        XCTAssertEqual(summary.decisions.count, 1)
        XCTAssertTrue(summary.actions.contains { $0.when == "jeudi prochain" })
        XCTAssertTrue(summary.timeMentions.contains("14h30"))
        XCTAssertTrue(summary.keywords.contains { $0.word == "suivi" })
        let text = summary.text()
        XCTAssertTrue(text.contains("Questions :"))
        XCTAssertTrue(text.contains("Décision"))
        XCTAssertEqual(CaptionAnalyzer.analyze([]), .empty)
    }
}

final class CaptionRotationTests: XCTestCase {

    func testRotationOnPauseAndLimits() {
        var p = CaptionRotationPolicy(now: 0, pause: 1.2, softLimit: 45, softStability: 0.5, hardLimit: 55)
        XCTAssertEqual(p.decide(now: 10), .keep)
        XCTAssertEqual(p.decide(now: 56), .restartSilently, "silence trop long : on relance sans rien finaliser")

        XCTAssertTrue(p.observe(text: "bonjour", now: 2))
        XCTAssertFalse(p.observe(text: "bonjour ", now: 2.5), "même texte après nettoyage")
        XCTAssertEqual(p.decide(now: 2.8), .keep)
        XCTAssertEqual(p.decide(now: 3.3), .finalize(byLimit: false))
        XCTAssertEqual(p.segmentStart, 1.4, accuracy: 1e-9)
        XCTAssertEqual(p.segmentEnd, 2, accuracy: 1e-9)

        p.reset(now: 100)
        p.observe(text: "longue phrase", now: 146)
        XCTAssertEqual(p.decide(now: 146.2), .keep)
        XCTAssertEqual(p.decide(now: 146.6), .finalize(byLimit: true), "limite douce + texte stable")
        p.observe(text: "longue phrase qui continue", now: 155)
        XCTAssertEqual(p.decide(now: 155.1), .finalize(byLimit: true), "limite dure")
    }

    func testLevelNormalization() {
        XCTAssertEqual(CaptionLevel.normalized(rms: 0), 0)
        XCTAssertEqual(CaptionLevel.normalized(rms: .nan), 0)
        XCTAssertEqual(CaptionLevel.normalized(rms: 1), 1)
        let mid = CaptionLevel.normalized(rms: pow(10, -30.0 / 20))   // −30 dB → milieu
        XCTAssertEqual(mid, 0.5, accuracy: 1e-9)
    }

    func testDemoScriptIsOrdered() {
        let offsets = CaptionDemo.script.map(\.offset)
        XCTAssertEqual(offsets, offsets.sorted())
        XCTAssertGreaterThan(CaptionDemo.totalDuration, 40)
    }
}
