import XCTest
@testable import NexusCore

/// v0.5 système — gestes de navigation (main ouverte, balayage, poing, pouce levé).
final class SystemGestureTests: XCTestCase {
    /// Pas de temps exact en binaire (évite les arrondis sur les seuils).
    private let dt = 0.125

    private func hand(_ id: Int, _ gesture: HandGesture, x: Double = 0.5, y: Double = 0.5) -> TrackedHand {
        TrackedHand(id: id, pose: HandPose(joints: [.wrist: NPoint(x: x, y: y)]), gesture: gesture, pointer: nil)
    }

    func testPalmHoldOpensHomeThenSwitcher() {
        var r = SystemGestureRecognizer()
        var panel = false
        var events: [(Double, SystemGestureEvent)] = []
        for i in 0...20 {
            let t = Double(i) * dt
            if let e = r.update(hands: [hand(1, .openPalm)], time: t, panelVisible: panel, suggestionVisible: false) {
                events.append((t, e))
                panel = true
            }
            if i == 4 { XCTAssertEqual(r.holdProgress, 0.5, accuracy: 1e-9) }
        }
        XCTAssertEqual(events.map { $0.1 }, [.showHome, .showSwitcher])
        XCTAssertEqual(events.first?.0, 1.0)
        XCTAssertEqual(events.last?.0, 2.0)
    }

    func testMovingPalmTriggersNothing() {
        var r = SystemGestureRecognizer()
        for i in 0...24 {
            let t = Double(i) * dt
            let e = r.update(hands: [hand(1, .openPalm, x: 0.2 + 0.02 * Double(i))], time: t,
                             panelVisible: false, suggestionVisible: false)
            XCTAssertNil(e, "t = \(t)")
        }
    }

    func testSwipeThenFistActivates() {
        var r = SystemGestureRecognizer()
        var events: [SystemGestureEvent] = []
        func feed(_ hands: [TrackedHand], _ t: Double) {
            if let e = r.update(hands: hands, time: t, panelVisible: true, suggestionVisible: false) { events.append(e) }
        }
        feed([hand(1, .openPalm, x: 0.30)], 0)
        feed([hand(1, .openPalm, x: 0.30)], 0.125)
        feed([hand(1, .openPalm, x: 0.45)], 0.25)     // balayage vers la droite
        for i in 3...12 { feed([hand(1, .openPalm, x: 0.45)], Double(i) * dt) }   // immobile 1,25 s : pas de retour
        feed([hand(1, .fist, x: 0.45)], 1.625)        // poing juste après
        XCTAssertEqual(events, [.moveFocus(1), .activate])

        var left = SystemGestureRecognizer()
        _ = left.update(hands: [hand(1, .openPalm, x: 0.6)], time: 0, panelVisible: true, suggestionVisible: false)
        XCTAssertEqual(left.update(hands: [hand(1, .openPalm, x: 0.45)], time: 0.125, panelVisible: true, suggestionVisible: false),
                       .moveFocus(-1))
        var mirrored = SystemGestureRecognizer()
        _ = mirrored.update(hands: [hand(1, .openPalm, x: 0.6)], time: 0, panelVisible: true, suggestionVisible: false, mirrored: true)
        XCTAssertEqual(mirrored.update(hands: [hand(1, .openPalm, x: 0.45)], time: 0.125, panelVisible: true,
                                       suggestionVisible: false, mirrored: true),
                       .moveFocus(1))
    }

    func testStillPalmOnOpenPanelGoesBack() {
        var r = SystemGestureRecognizer()
        var events: [SystemGestureEvent] = []
        for i in 0...10 {
            if let e = r.update(hands: [hand(1, .openPalm)], time: Double(i) * dt, panelVisible: true, suggestionVisible: false) {
                events.append(e)
            }
        }
        XCTAssertEqual(events, [.dismiss])
    }

    func testFistRightAfterOpeningHomeDoesNotLaunchAnything() {
        var r = SystemGestureRecognizer()
        var panel = false
        for i in 0...8 {
            if r.update(hands: [hand(1, .openPalm)], time: Double(i) * dt, panelVisible: panel, suggestionVisible: false) == .showHome {
                panel = true
            }
        }
        XCTAssertTrue(panel)
        XCTAssertNil(r.update(hands: [hand(1, .fist)], time: 1.125, panelVisible: true, suggestionVisible: false))
        // Une nouvelle main ouverte, panneau affiché, puis poing : là, on ouvre.
        _ = r.update(hands: [], time: 2.0, panelVisible: true, suggestionVisible: false)
        _ = r.update(hands: [hand(1, .openPalm)], time: 2.125, panelVisible: true, suggestionVisible: false)
        _ = r.update(hands: [hand(1, .openPalm)], time: 2.25, panelVisible: true, suggestionVisible: false)
        XCTAssertEqual(r.update(hands: [hand(1, .fist)], time: 2.375, panelVisible: true, suggestionVisible: false), .activate)
    }

    func testFistAloneOrLateDoesNothing() {
        var r = SystemGestureRecognizer()
        XCTAssertNil(r.update(hands: [hand(1, .fist)], time: 0, panelVisible: true, suggestionVisible: false))
        _ = r.update(hands: [hand(1, .openPalm)], time: 1, panelVisible: true, suggestionVisible: false)
        XCTAssertNil(r.update(hands: [hand(1, .fist)], time: 2, panelVisible: true, suggestionVisible: false), "trop tard")
    }

    func testThumbsUpAcceptsOnlyVisibleSuggestionOnce() {
        var r = SystemGestureRecognizer()
        var accepted = 0
        for i in 0...16 {
            if r.update(hands: [hand(2, .thumbsUp)], time: Double(i) * dt, panelVisible: false, suggestionVisible: true) == .acceptSuggestion {
                accepted += 1
            }
        }
        XCTAssertEqual(accepted, 1)
        var none = SystemGestureRecognizer()
        for i in 0...16 {
            XCTAssertNil(none.update(hands: [hand(2, .thumbsUp)], time: Double(i) * dt, panelVisible: false, suggestionVisible: false))
        }
    }

    func testResetForgetsHold() {
        var r = SystemGestureRecognizer()
        for i in 0...6 { _ = r.update(hands: [hand(1, .openPalm)], time: Double(i) * dt, panelVisible: false, suggestionVisible: false) }
        r.reset()
        XCTAssertEqual(r.holdProgress, 0)
        XCTAssertNil(r.update(hands: [hand(1, .openPalm)], time: 0.875, panelVisible: false, suggestionVisible: false))
        XCTAssertNil(r.update(hands: [hand(1, .openPalm)], time: 1.0, panelVisible: false, suggestionVisible: false),
                     "le chrono est reparti à 0,875 s")
    }

    func testEventsMapToSystemActions() {
        XCTAssertEqual(SystemGestureEvent.showHome.action, .showHome)
        XCTAssertEqual(SystemGestureEvent.showSwitcher.action, .showSwitcher)
        XCTAssertEqual(SystemGestureEvent.dismiss.action, .dismiss)
        XCTAssertEqual(SystemGestureEvent.moveFocus(-1).action, .moveFocus(-1))
        XCTAssertEqual(SystemGestureEvent.activate.action, .activateFocused)
        XCTAssertEqual(SystemGestureEvent.acceptSuggestion.action, .acceptSuggestion)
    }
}
