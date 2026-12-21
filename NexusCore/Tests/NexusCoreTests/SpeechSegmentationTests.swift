import XCTest
@testable import NexusCore

// v0.5 voix — détection d'activité vocale, fusion hybride Apple + Whisper, filtre Whisper, choix du modèle,
// geste « parler ».

private func w(_ text: String, _ start: Double, _ end: Double) -> TimedSpeech {
    TimedSpeech(text: text, start: start, end: end)
}

final class SpeechActivityDetectorTests: XCTestCase {
    private let silence = 0.0003   // ≈ −70 dBFS
    private let voice = 0.05       // ≈ −26 dBFS
    private let frame = 0.05

    /// Joue des trames (rms, durée en nombre de trames) et renvoie les évènements.
    private func run(_ d: inout SpeechActivityDetector, _ plan: [(Double, Int)], from start: Double = 0) -> [SpeechActivityEvent] {
        var events: [SpeechActivityEvent] = []
        var index = Int((start / frame).rounded())
        for (rms, count) in plan {
            for _ in 0..<count {
                events += d.process(rms: rms, start: Double(index) * frame, duration: frame)
                index += 1
            }
        }
        return events
    }

    func testSegmentWithPreAndPostRoll() {
        var d = SpeechActivityDetector()
        let events = run(&d, [(silence, 20), (voice, 20), (silence, 30)])
        guard case .speechStarted(let at)? = events.first else { return XCTFail("pas de début : \(events)") }
        XCTAssertEqual(at, 0.7, accuracy: 0.051)
        let segments = events.compactMap { event -> (Double, Double, Bool)? in
            if case .segment(let start, let end, let forced) = event { return (start, end, forced) }
            return nil
        }
        XCTAssertEqual(segments.count, 1)
        XCTAssertEqual(segments[0].0, 0.7, accuracy: 0.051)
        XCTAssertEqual(segments[0].1, 2.2, accuracy: 0.051)
        XCTAssertFalse(segments[0].2)
        XCTAssertFalse(d.isSpeaking)
    }

    func testShortClickIsDiscarded() {
        var d = SpeechActivityDetector()
        let events = run(&d, [(silence, 20), (voice, 4), (silence, 30)])
        XCTAssertTrue(events.contains(.discarded))
        XCTAssertFalse(events.contains { if case .segment = $0 { return true }; return false })
    }

    func testLongSpeechIsCutAndContinues() {
        var d = SpeechActivityDetector()
        let events = run(&d, [(silence, 10), (voice, 340), (silence, 30)])
        let forced = events.filter { if case .segment(_, _, true) = $0 { return true }; return false }
        XCTAssertEqual(forced.count, 1)
        let starts = events.filter { if case .speechStarted = $0 { return true }; return false }
        XCTAssertEqual(starts.count, 2)
        let natural = events.filter { if case .segment(_, _, false) = $0 { return true }; return false }
        XCTAssertEqual(natural.count, 1)
    }

    func testFlushClosesOpenSegment() {
        var d = SpeechActivityDetector()
        _ = run(&d, [(silence, 10), (voice, 20)])
        XCTAssertTrue(d.isSpeaking)
        let events = d.flush()
        XCTAssertEqual(events.count, 1)
        if case .segment = events[0] {} else { XCTFail("segment attendu") }
        XCTAssertFalse(d.isSpeaking)
    }

    func testDecibels() {
        XCTAssertEqual(SpeechActivityDetector.decibels(rms: 1), 0, accuracy: 1e-9)
        XCTAssertEqual(SpeechActivityDetector.decibels(rms: 0.1), -20, accuracy: 1e-9)
        XCTAssertEqual(SpeechActivityDetector.decibels(rms: 0), -180)
    }
}

final class HybridCaptionMergerTests: XCTestCase {

    private func appleWords() -> [TimedSpeech] {
        [w("bonjour", 1.0, 1.4), w("a", 1.4, 1.5), w("tous", 1.5, 1.9)]
    }

    func testWhisperReplacesAppleText() {
        var m = HybridCaptionMerger()
        _ = m.speechStarted(at: 0.7)
        m.appleVolatile([w("bonjour", 1.0, 1.4), w("à", 1.4, 1.5), w("tous", 1.5, 1.9)])
        XCTAssertEqual(m.display?.text, "bonjour à tous")
        m.appleFinal(appleWords(), rangeEnd: 1.9)
        XCTAssertTrue(m.volatileWords.isEmpty)
        XCTAssertEqual(m.flush(now: 2.0), [])
        let id = m.speechEnded(start: 0.7, end: 2.1, now: 2.6)
        XCTAssertNotNil(id)
        XCTAssertEqual(m.flush(now: 2.7), [])
        XCTAssertEqual(m.display?.text, "bonjour a tous")           // texte d'Apple affiché en attendant
        m.refined(id: id!, text: " Bonjour à tous.")
        let out = m.flush(now: 3.0)
        XCTAssertEqual(out, [HybridCaptionCommit(text: "Bonjour à tous.", start: 0.7, end: 2.1, refined: true)])
        XCTAssertNil(m.display)
        XCTAssertEqual(m.refinedCount, 1)
        // Résultat finalisé d'Apple arrivé en retard pour ce segment : ignoré (déjà remplacé).
        m.appleFinal([w("tous", 1.6, 1.9)], rangeEnd: 1.9)
        XCTAssertEqual(m.flush(now: 3.1), [])
    }

    func testFailureKeepsAppleText() {
        var m = HybridCaptionMerger()
        _ = m.speechStarted(at: 0.7)
        m.appleFinal(appleWords(), rangeEnd: 1.9)
        let id = m.speechEnded(start: 0.7, end: 2.1, now: 2.6)!
        m.refinementFailed(id: id)
        let out = m.flush(now: 2.8)
        XCTAssertEqual(out.map(\.text), ["bonjour a tous"])
        XCTAssertEqual(out.first?.refined, false)
        XCTAssertEqual(m.keptAppleCount, 1)
    }

    func testTimeoutKeepsAppleText() {
        var m = HybridCaptionMerger()
        _ = m.speechStarted(at: 0.7)
        m.appleFinal(appleWords(), rangeEnd: 1.9)
        _ = m.speechEnded(start: 0.7, end: 2.1, now: 2.6)
        XCTAssertEqual(m.flush(now: 5.0), [])
        XCTAssertEqual(m.flush(now: 8.7).map(\.text), ["bonjour a tous"])
    }

    func testHallucinationIsRejected() {
        var m = HybridCaptionMerger()
        _ = m.speechStarted(at: 0.7)
        m.appleFinal(appleWords(), rangeEnd: 1.9)
        let id = m.speechEnded(start: 0.7, end: 2.1, now: 2.6)!
        m.refined(id: id, text: "Sous-titres réalisés par la communauté d'Amara.org")
        XCTAssertEqual(m.flush(now: 3).map(\.text), ["bonjour a tous"])
    }

    func testTooManyWordsIsRejected() {
        var m = HybridCaptionMerger()
        _ = m.speechStarted(at: 0.7)
        m.appleFinal(appleWords(), rangeEnd: 1.9)
        let id = m.speechEnded(start: 0.7, end: 2.1, now: 2.6)!
        m.refined(id: id, text: String(repeating: "mot différent ", count: 12))
        XCTAssertEqual(m.flush(now: 3).first?.refined, false)
    }

    func testUndetectedSpeechPassesThrough() {
        var m = HybridCaptionMerger()
        m.appleFinal([w("oui", 0.1, 0.4)], rangeEnd: 0.4)
        XCTAssertEqual(m.flush(now: 1), [HybridCaptionCommit(text: "oui", start: 0.1, end: 0.4, refined: false)])
    }

    func testWindowsCommitInOrder() {
        var m = HybridCaptionMerger()
        _ = m.speechStarted(at: 0)
        m.appleFinal([w("un", 0.5, 1.0)], rangeEnd: 1.0)
        let a = m.speechEnded(start: 0, end: 2, now: 2.5)!
        _ = m.speechStarted(at: 3)
        m.appleFinal([w("deux", 3.5, 4.0)], rangeEnd: 4.0)
        let b = m.speechEnded(start: 3, end: 5, now: 5.5)!
        m.refined(id: b, text: "Deux.")
        XCTAssertEqual(m.flush(now: 5.6), [])                       // le premier segment n'est pas encore corrigé
        XCTAssertEqual(m.display?.text, "un Deux.")
        m.refined(id: a, text: "Un.")
        XCTAssertEqual(m.flush(now: 5.7).map(\.text), ["Un.", "Deux."])
    }

    func testWhisperOnlyTextNeedsLongEnoughSegment() {
        var m = HybridCaptionMerger()
        _ = m.speechStarted(at: 0)
        let a = m.speechEnded(start: 0, end: 1.0, now: 1.2)!
        m.refined(id: a, text: "Bonjour.")
        XCTAssertEqual(m.flush(now: 1.3).map(\.text), ["Bonjour."])
        _ = m.speechStarted(at: 2)
        let b = m.speechEnded(start: 2, end: 2.3, now: 2.5)!
        m.refined(id: b, text: "Merci.")
        XCTAssertEqual(m.flush(now: 2.6), [])
    }

    func testFinishAllCommitsEverything() {
        var m = HybridCaptionMerger()
        _ = m.speechStarted(at: 0.7)
        m.appleFinal(appleWords(), rangeEnd: 1.9)
        m.appleVolatile([w("encore", 2.0, 2.3)])
        let out = m.finishAll(now: 3)
        XCTAssertEqual(out.map(\.text), ["bonjour a tous"])
        XCTAssertTrue(m.windows.isEmpty)
        XCTAssertNil(m.display)
    }

    func testDiscardedWindowLeavesAppleText() {
        var m = HybridCaptionMerger()
        _ = m.speechStarted(at: 0.7)
        m.appleFinal([w("hm", 0.8, 0.9)], rangeEnd: 0.9)
        m.discardOpenWindow()
        XCTAssertEqual(m.flush(now: 1).map(\.text), ["hm"])
    }
}

final class WhisperTextFilterTests: XCTestCase {
    func testCleaning() {
        XCTAssertEqual(WhisperTextFilter.clean("[Musique] Bonjour à tous "), "Bonjour à tous")
        XCTAssertEqual(WhisperTextFilter.clean("(rires) Oui ♪"), "Oui")
        XCTAssertNil(WhisperTextFilter.clean("(applaudissements)"))
        XCTAssertNil(WhisperTextFilter.clean("   "))
        XCTAssertNil(WhisperTextFilter.clean("Sous-titres réalisés par la communauté d'Amara.org"))
        XCTAssertNil(WhisperTextFilter.clean("Merci d'avoir regardé cette vidéo !"))
        XCTAssertEqual(WhisperTextFilter.clean("oui oui oui oui oui"), "oui oui oui")
    }
}

final class WhisperModelCatalogTests: XCTestCase {
    func testDeviceClasses() {
        XCTAssertEqual(WhisperModelCatalog.deviceClass("iPad16,3"), .appleSiliconM)   // iPad Pro M4 11"
        XCTAssertEqual(WhisperModelCatalog.deviceClass("iPad13,4"), .appleSiliconM)   // iPad Pro M1
        XCTAssertEqual(WhisperModelCatalog.deviceClass("iPad16,1"), .recentA)         // iPad mini A17 Pro
        XCTAssertEqual(WhisperModelCatalog.deviceClass("iPad13,1"), .midA)            // iPad Air 4 (A14)
        XCTAssertEqual(WhisperModelCatalog.deviceClass("iPhone13,2"), .midA)          // iPhone 12
        XCTAssertEqual(WhisperModelCatalog.deviceClass("iPhone15,2"), .recentA)       // iPhone 14 Pro
        XCTAssertEqual(WhisperModelCatalog.deviceClass("iPhone12,1"), .oldA)          // iPhone 11
        XCTAssertEqual(WhisperModelCatalog.deviceClass("arm64"), .unknown)            // simulateur
    }

    func testRecommendations() {
        XCTAssertEqual(WhisperModelCatalog.recommended(deviceIdentifier: "iPad16,3", physicalMemoryGB: 8),
                       WhisperModelCatalog.largeTurbo)
        XCTAssertEqual(WhisperModelCatalog.recommended(deviceIdentifier: "iPhone13,2", physicalMemoryGB: 3.7),
                       WhisperModelCatalog.small)
        XCTAssertEqual(WhisperModelCatalog.options(deviceIdentifier: "iPhone13,2", physicalMemoryGB: 3.7),
                       [WhisperModelCatalog.small, WhisperModelCatalog.base])
        XCTAssertEqual(WhisperModelCatalog.recommended(deviceIdentifier: "iPhone16,1", physicalMemoryGB: 7.5),
                       WhisperModelCatalog.largeTurbo)
        XCTAssertEqual(WhisperModelCatalog.recommended(deviceIdentifier: "iPhone15,2", physicalMemoryGB: 5.6),
                       WhisperModelCatalog.small)
        XCTAssertEqual(WhisperModelCatalog.recommended(deviceIdentifier: "arm64", physicalMemoryGB: 16),
                       WhisperModelCatalog.base)
        XCTAssertEqual(WhisperModelCatalog.option(variant: "openai_whisper-small"), WhisperModelCatalog.small)
    }
}

final class TalkGestureTests: XCTestCase {
    private let wrist = NPoint(x: 0.5, y: 0.8)
    private let middleMCP = NPoint(x: 0.5, y: 0.6)

    private func hand(thumb: NPoint, index: NPoint, middle: NPoint, id: Int = 1) -> TrackedHand {
        let pose = HandPose(joints: [.wrist: wrist, .middleMCP: middleMCP, .thumbTip: thumb,
                                     .indexTip: index, .middleTip: middle])
        return TrackedHand(id: id, pose: pose, gesture: .none, pointer: nil)
    }

    private var openHand: TrackedHand {
        hand(thumb: NPoint(x: 0.65, y: 0.55), index: NPoint(x: 0.40, y: 0.40), middle: NPoint(x: 0.5, y: 0.4))
    }
    private var pressed: TrackedHand {
        hand(thumb: NPoint(x: 0.55, y: 0.45), index: NPoint(x: 0.40, y: 0.40), middle: NPoint(x: 0.56, y: 0.44))
    }
    /// Pincement pouce-INDEX (sélection) : ne doit pas déclencher la parole.
    private var indexPinch: TrackedHand {
        hand(thumb: NPoint(x: 0.42, y: 0.41), index: NPoint(x: 0.40, y: 0.40), middle: NPoint(x: 0.5, y: 0.4))
    }

    func testHoldStartsAndReleaseEnds() {
        var g = TalkGestureTracker()
        XCTAssertNil(g.update(hands: [openHand], now: 0))
        XCTAssertNil(g.update(hands: [pressed], now: 0.1))
        XCTAssertNil(g.update(hands: [pressed], now: 0.2))
        XCTAssertEqual(g.update(hands: [pressed], now: 0.45), .began(handID: 1))
        XCTAssertTrue(g.isActive)
        XCTAssertNil(g.update(hands: [pressed], now: 0.6))
        XCTAssertNil(g.update(hands: [openHand], now: 0.7))              // relâchement toléré 0,25 s
        XCTAssertEqual(g.update(hands: [openHand], now: 0.96), .ended(handID: 1))
        XCTAssertFalse(g.isActive)
    }

    func testNeedsArmingAndRelease() {
        var g = TalkGestureTracker()
        // Main entrée déjà « pincée » : rien.
        for i in 0..<10 { XCTAssertNil(g.update(hands: [pressed], now: Double(i) * 0.1)) }
        XCTAssertFalse(g.isActive)
    }

    func testIndexPinchIsNotTalk() {
        var g = TalkGestureTracker()
        _ = g.update(hands: [openHand], now: 0)
        for i in 1...10 { XCTAssertNil(g.update(hands: [indexPinch], now: Double(i) * 0.1)) }
        XCTAssertFalse(g.isActive)
    }

    func testHandLostEndsGesture() {
        var g = TalkGestureTracker()
        _ = g.update(hands: [openHand], now: 0)
        _ = g.update(hands: [pressed], now: 0.1)
        XCTAssertEqual(g.update(hands: [pressed], now: 0.45), .began(handID: 1))
        XCTAssertNil(g.update(hands: [], now: 0.8))
        XCTAssertEqual(g.update(hands: [], now: 1.0), .ended(handID: 1))
    }

    func testResetEndsActiveGesture() {
        var g = TalkGestureTracker()
        _ = g.update(hands: [openHand], now: 0)
        _ = g.update(hands: [pressed], now: 0.1)
        _ = g.update(hands: [pressed], now: 0.45)
        XCTAssertEqual(g.reset(), .ended(handID: 1))
        XCTAssertNil(g.reset())
    }
}
