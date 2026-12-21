import XCTest
@testable import NexusCore

/// v0.5 navigateur — gestes des mains sur les fenêtres web (clic, défilement, déplacement, deux mains,
/// arbitrage avec la sélection d'objets).
final class BrowserHandsTests: XCTestCase {

    /// Fenêtre de 600 × 500 centrée en (500, 400) : cadre (200…800, 150…650), contenu sous y = 202.
    private let main = BrowserWindowSnapshot(id: 1, transform: BrowserWindowTransform(
        center: NPoint(x: 500, y: 400), size: NSize(width: 600, height: 500)))

    private func hand(_ id: Int, _ x: Double, _ y: Double, _ r: Double, _ g: HandGesture = .none) -> BrowserHandInput {
        BrowserHandInput(handID: id, cursor: NPoint(x: x, y: y), readiness: r, gesture: g)
    }

    /// Fait jouer une suite d'images (une liste de mains par image, 1/30 s d'écart), renvoie les actions.
    @discardableResult
    private func play(_ engine: BrowserHandEngine, _ frames: [[BrowserHandInput]], windows: [BrowserWindowSnapshot]? = nil,
                      start: Double = 0, dt: Double = 1.0 / 30) -> (actions: [BrowserHandAction], last: BrowserHandOutput) {
        var actions: [BrowserHandAction] = []
        var last = BrowserHandOutput()
        for (i, f) in frames.enumerated() {
            last = engine.update(hands: f, windows: windows ?? [main], now: start + Double(i) * dt)
            actions += last.actions
        }
        return (actions, last)
    }

    private func clicks(_ actions: [BrowserHandAction]) -> [BrowserHitRegion] {
        actions.compactMap { (a: BrowserHandAction) -> BrowserHitRegion? in
            if case .click(_, let r) = a { return r }
            return nil
        }
    }

    // MARK: Curseur

    func testCursorIsThumbIndexMidpoint() {
        var pose = HandPose(joints: [.thumbTip: NPoint(x: 0.4, y: 0.5), .indexTip: NPoint(x: 0.5, y: 0.5)])
        XCTAssertEqual(BrowserHandCursor.point(pose), NPoint(x: 0.45, y: 0.5))
        pose.joints[.thumbTip] = nil
        XCTAssertEqual(BrowserHandCursor.point(pose), NPoint(x: 0.5, y: 0.5))
        XCTAssertNil(BrowserHandCursor.point(HandPose(joints: [:])))
    }

    // MARK: Survol et arbitrage

    func testHoverCapturesTheHandOnlyAboveAWindow() {
        let engine = BrowserHandEngine()
        let over = engine.update(hands: [hand(1, 500, 400, 0.1), hand(2, 50, 50, 0.1)], windows: [main], now: 0)
        XCTAssertEqual(over.capturedHandIDs, [1])
        XCTAssertEqual(over.cursors.count, 1)
        XCTAssertEqual(over.cursors.first?.phase, .hovering)
        XCTAssertEqual(over.cursors.first?.windowID, 1)
        XCTAssertTrue(over.actions.isEmpty)
        // Sans fenêtre : rien n'est capturé.
        XCTAssertTrue(engine.update(hands: [hand(1, 500, 400, 0.1)], windows: [], now: 0.03).capturedHandIDs.isEmpty)
    }

    func testPinchStartedOutsideBelongsToTheScene() {
        let engine = BrowserHandEngine()
        let r = play(engine, [
            [hand(1, 100, 80, 0.1)],
            [hand(1, 100, 80, 1)],          // pincement hors fenêtre : pour la sélection d'objets
            [hand(1, 300, 300, 1)],         // glisse au-dessus de la fenêtre en pinçant
            [hand(1, 500, 400, 1)],
        ])
        XCTAssertTrue(r.actions.isEmpty)
        XCTAssertTrue(r.last.capturedHandIDs.isEmpty, "la main reste à la scène jusqu'au relâchement")
        // Relâchée puis au-dessus de la fenêtre : capturée.
        let after = play(engine, [[hand(1, 500, 400, 0.1)]], start: 0.2)
        XCTAssertEqual(after.last.capturedHandIDs, [1])
    }

    func testPinchStartedOnAWindowStaysWithItWhenLeaving() {
        let engine = BrowserHandEngine()
        let r = play(engine, [
            [hand(1, 500, 160, 0.1)],
            [hand(1, 500, 160, 1)],
            [hand(1, 500, 60, 1)],          // sort de la fenêtre par le haut en la tirant
        ])
        XCTAssertEqual(r.last.capturedHandIDs, [1])
        XCTAssertTrue(r.actions.contains(.move(windowID: 1, center: NPoint(x: 500, y: 300))))
    }

    func testFrontWindowWins() {
        let front = BrowserWindowSnapshot(id: 2, transform: BrowserWindowTransform(
            center: NPoint(x: 600, y: 450), size: NSize(width: 400, height: 400)))
        let engine = BrowserHandEngine()
        let out = engine.update(hands: [hand(1, 600, 450, 0.1)], windows: [main, front], now: 0)
        XCTAssertEqual(out.cursors.first?.windowID, 2)
        let back = BrowserHandEngine().update(hands: [hand(1, 600, 450, 0.1)], windows: [front, main], now: 0)
        XCTAssertEqual(back.cursors.first?.windowID, 1)
    }

    // MARK: Clic

    func testQuickPinchClicksWhereThePinchStarted() {
        let engine = BrowserHandEngine()
        let r = play(engine, [
            [hand(1, 500, 400, 0.1)],
            [hand(1, 500, 400, 0.95)],
            [hand(1, 503, 404, 0.95)],      // léger tremblement
            [hand(1, 506, 406, 0.2)],
        ])
        XCTAssertEqual(r.actions.first, .focus(windowID: 1))
        XCTAssertEqual(clicks(r.actions), [.content(NPoint(x: 300, y: 198))])
    }

    func testPinchOnCloseButtonClicksIt() {
        let r = play(BrowserHandEngine(), [
            [hand(1, 226, 176, 0.1)], [hand(1, 226, 176, 1, .pinch)], [hand(1, 226, 176, 0.1)],
        ])
        XCTAssertEqual(clicks(r.actions), [.control(.close)])
    }

    func testHandAlreadyPinchedWhenItAppearsDoesNothing() {
        let r = play(BrowserHandEngine(), [
            [hand(1, 500, 400, 1)], [hand(1, 500, 400, 1)], [hand(1, 500, 400, 0.1)],
        ])
        XCTAssertTrue(r.actions.isEmpty, "main jamais vue ouverte : pas armée")
    }

    func testFistAndOpenPalmNeverPress() {
        let r = play(BrowserHandEngine(), [
            [hand(1, 500, 400, 0.1)], [hand(1, 500, 400, 0.95, .fist)], [hand(1, 500, 400, 0.1)],
            [hand(1, 500, 400, 0.95, .openPalm)], [hand(1, 500, 400, 0.1)],
        ])
        XCTAssertTrue(clicks(r.actions).isEmpty)
    }

    func testLongPressIsNotAClick() {
        var frames: [[BrowserHandInput]] = [[hand(1, 500, 400, 0.1)]]
        frames += Array(repeating: [hand(1, 500, 400, 1)], count: 40)   // ≈ 1,3 s
        frames.append([hand(1, 500, 400, 0.1)])
        XCTAssertTrue(clicks(play(BrowserHandEngine(), frames).actions).isEmpty)
    }

    func testLostHandCancelsTheClick() {
        let r = play(BrowserHandEngine(), [
            [hand(1, 500, 400, 0.1)], [hand(1, 500, 400, 1)], [], [hand(1, 500, 400, 0.1)],
        ])
        XCTAssertTrue(clicks(r.actions).isEmpty)
    }

    func testFrameGapCancelsEverything() {
        let engine = BrowserHandEngine()
        play(engine, [[hand(1, 500, 400, 0.1)], [hand(1, 500, 400, 1)]])
        let late = engine.update(hands: [hand(1, 500, 400, 0.1)], windows: [main], now: 2)
        XCTAssertTrue(clicks(late.actions).isEmpty)
    }

    func testHysteresisKeepsThePinchThroughSmallOpenings() {
        let r = play(BrowserHandEngine(), [
            [hand(1, 500, 400, 0.1)], [hand(1, 500, 400, 0.9)], [hand(1, 500, 400, 0.7)],   // reste pincé (≥ 0,62)
            [hand(1, 500, 400, 0.9)], [hand(1, 500, 400, 0.3)],
        ])
        XCTAssertEqual(clicks(r.actions).count, 1, "un seul clic, pas deux")
    }

    // MARK: Défilement

    func testPinchDragInContentScrolls() {
        let engine = BrowserHandEngine()
        let r = play(engine, [
            [hand(1, 500, 400, 0.1)], [hand(1, 500, 400, 1)], [hand(1, 500, 410, 1)],
            [hand(1, 500, 430, 1)], [hand(1, 500, 460, 1)], [hand(1, 500, 460, 0.1)],
        ])
        let deltas = r.actions.compactMap { a -> NPoint? in
            if case .scroll(_, let d, _) = a { return d } else { return nil }
        }
        XCTAssertFalse(deltas.isEmpty)
        XCTAssertEqual(deltas.reduce(0) { $0 + $1.y }, 60, accuracy: 1e-6)
        XCTAssertEqual(deltas.reduce(0) { $0 + $1.x }, 0, accuracy: 1e-6)
        XCTAssertTrue(clicks(r.actions).isEmpty)
        guard case .scrollEnded(1, let v)? = r.actions.last else { return XCTFail("fin du défilement attendue") }
        XCTAssertGreaterThan(v.y, 0)
        XCTAssertEqual(r.last.capturedHandIDs, [1], "main relâchée au-dessus de la fenêtre : toujours capturée (survol)")
    }

    func testScrollDeltaIsInContentPointsWhenScaled() {
        let small = BrowserWindowSnapshot(id: 1, transform: BrowserWindowTransform(
            center: NPoint(x: 500, y: 400), size: NSize(width: 600, height: 500), scale: 0.5))
        let r = play(BrowserHandEngine(), [
            [hand(1, 500, 400, 0.1)], [hand(1, 500, 400, 1)], [hand(1, 500, 420, 1)], [hand(1, 500, 440, 1)],
        ], windows: [small])
        let total = r.actions.reduce(0.0) { (acc: Double, a: BrowserHandAction) -> Double in
            if case .scroll(_, let d, _) = a { return acc + d.y } else { return acc }
        }
        XCTAssertEqual(total, 80, accuracy: 1e-6, "40 points d'écran à l'échelle 0,5 = 80 points de page")
    }

    // MARK: Déplacement et redimensionnement

    func testDragOnTitleBarMovesTheWindow() {
        let r = play(BrowserHandEngine(), [
            [hand(1, 400, 170, 0.1)], [hand(1, 400, 170, 1)], [hand(1, 450, 195, 1)], [hand(1, 500, 220, 1)],
            [hand(1, 500, 220, 0.1)],
        ])
        XCTAssertTrue(r.actions.contains(.move(windowID: 1, center: NPoint(x: 600, y: 450))))
        XCTAssertEqual(r.actions.last, .manipulationEnded(windowID: 1))
        XCTAssertTrue(clicks(r.actions).isEmpty, "un glisser n'est pas un clic")
    }

    func testHoldingTheTitleBarGrabsWithoutMoving() {
        var frames: [[BrowserHandInput]] = [[hand(1, 500, 153, 0.1)]]
        frames += Array(repeating: [hand(1, 500, 153, 1)], count: 12)   // 0,37 s
        frames.append([hand(1, 500, 153, 0.1)])
        let r = play(BrowserHandEngine(), frames)
        XCTAssertTrue(r.actions.contains(.move(windowID: 1, center: NPoint(x: 500, y: 400))))
        XCTAssertEqual(r.actions.last, .manipulationEnded(windowID: 1))
        XCTAssertTrue(clicks(r.actions).isEmpty)
    }

    func testHandleResizesKeepingTheTopLeftCorner() {
        let r = play(BrowserHandEngine(), [
            [hand(1, 780, 630, 0.1)], [hand(1, 780, 630, 1)], [hand(1, 830, 670, 1)], [hand(1, 830, 670, 0.1)],
        ])
        XCTAssertTrue(r.actions.contains(.resize(windowID: 1, size: NSize(width: 650, height: 540),
                                                 center: NPoint(x: 525, y: 420))))
        XCTAssertEqual(r.actions.last, .manipulationEnded(windowID: 1))
    }

    func testClosedWindowMakesTheHandInert() {
        let engine = BrowserHandEngine()
        play(engine, [[hand(1, 400, 170, 0.1)], [hand(1, 400, 170, 1)]])
        let gone = engine.update(hands: [hand(1, 480, 260, 1)], windows: [], now: 0.1)
        XCTAssertTrue(gone.actions.isEmpty)
        let released = engine.update(hands: [hand(1, 480, 260, 0.1)], windows: [], now: 0.13)
        XCTAssertTrue(released.actions.isEmpty)
    }

    // MARK: Deux mains

    func testTwoHandsScaleAndTilt() {
        let engine = BrowserHandEngine()
        let r = play(engine, [
            [hand(1, 350, 400, 0.1), hand(2, 650, 400, 0.1)],
            [hand(1, 350, 400, 1), hand(2, 650, 400, 0.1)],
            [hand(1, 350, 400, 1), hand(2, 650, 400, 1)],       // la 2e main rejoint : deux mains
            [hand(1, 300, 400, 1), hand(2, 700, 400, 1)],       // écart 300 → 400
        ])
        guard case .transform(1, let scale, let tx, let ty)? = r.actions.last else { return XCTFail("transformation attendue") }
        XCTAssertEqual(scale, 4.0 / 3.0, accuracy: 1e-9)
        XCTAssertEqual(tx, 0, accuracy: 1e-9)
        XCTAssertEqual(ty, 0, accuracy: 1e-9)
        XCTAssertEqual(r.last.cursors.map(\.phase), [.twoHands, .twoHands])
        XCTAssertTrue(clicks(r.actions).isEmpty)

        // Les deux mains montent de 110 points (zone morte 10) : le haut s'éloigne de 12°.
        let up = engine.update(hands: [hand(1, 300, 290, 1), hand(2, 700, 290, 1)], windows: [main], now: 0.2)
        guard case .transform(1, _, let tx2, let ty2)? = up.actions.last else { return XCTFail("transformation attendue") }
        XCTAssertEqual(tx2, 12, accuracy: 1e-9)
        XCTAssertEqual(ty2, 0, accuracy: 1e-9)

        // Vers la droite : le bord droit s'éloigne.
        let right = engine.update(hands: [hand(1, 410, 290, 1), hand(2, 810, 290, 1)], windows: [main], now: 0.23)
        guard case .transform(1, _, _, let ty3)? = right.actions.last else { return XCTFail("transformation attendue") }
        XCTAssertEqual(ty3, 12, accuracy: 1e-9)

        // Une main lâche : fin de la manipulation, l'autre devient inerte (pas de saut de position).
        let one = engine.update(hands: [hand(1, 410, 290, 1), hand(2, 810, 290, 0.1)], windows: [main], now: 0.26)
        XCTAssertTrue(one.actions.contains(.manipulationEnded(windowID: 1)))
        let moved = engine.update(hands: [hand(1, 200, 200, 1), hand(2, 810, 290, 0.1)], windows: [main], now: 0.29)
        XCTAssertTrue(moved.actions.isEmpty)
        XCTAssertEqual(moved.cursors.first(where: { $0.handID == 1 })?.phase, .inert)
        let released = engine.update(hands: [hand(1, 200, 200, 0.1), hand(2, 810, 290, 0.1)], windows: [main], now: 0.32)
        XCTAssertTrue(clicks(released.actions).isEmpty)
    }

    func testTwoHandsScaleIsBounded() {
        let engine = BrowserHandEngine()
        let r = play(engine, [
            [hand(1, 480, 400, 0.1), hand(2, 520, 400, 0.1)],
            [hand(1, 480, 400, 1), hand(2, 520, 400, 1)],
            [hand(1, 100, 400, 1), hand(2, 900, 400, 1)],
        ])
        guard case .transform(_, let scale, _, _)? = r.actions.last else { return XCTFail("transformation attendue") }
        XCTAssertEqual(scale, BrowserWindowTransform.maxScale)
    }

    func testSecondHandOnAnotherWindowDoesNotJoin() {
        let other = BrowserWindowSnapshot(id: 2, transform: BrowserWindowTransform(
            center: NPoint(x: 1200, y: 400), size: NSize(width: 400, height: 400)))
        let r = play(BrowserHandEngine(), [
            [hand(1, 400, 170, 0.1), hand(2, 1200, 400, 0.1)],
            [hand(1, 400, 170, 1), hand(2, 1200, 400, 0.1)],
            [hand(1, 400, 170, 1), hand(2, 1200, 400, 1)],
            [hand(1, 400, 170, 1), hand(2, 1200, 400, 0.1)],
        ], windows: [main, other])
        XCTAssertFalse(r.actions.contains { (a: BrowserHandAction) -> Bool in
            if case .transform = a { return true }
            return false
        })
        XCTAssertEqual(clicks(r.actions), [.content(NPoint(x: 200, y: 148))])
    }

    // MARK: Élan

    func testMomentumDecaysAndStops() {
        var m = BrowserScrollMomentum(velocity: NPoint(x: 0, y: 1000))
        var total = 0.0
        var steps = 0
        while !m.isFinished && steps < 1000 {
            total += m.step(1.0 / 60).y
            steps += 1
        }
        XCTAssertTrue(m.isFinished)
        XCTAssertGreaterThan(total, 300)
        XCTAssertLessThan(total, 335)
        XCTAssertEqual(m.step(0.016), .zero)
    }

    func testMomentumSpeedIsCapped() {
        let m = BrowserScrollMomentum(velocity: NPoint(x: 30_000, y: 40_000))
        XCTAssertEqual(m.velocity.length, BrowserScrollMomentum.maxSpeed, accuracy: 1e-6)
        XCTAssertTrue(BrowserScrollMomentum(velocity: NPoint(x: .nan, y: 0)).isFinished)
    }
}
