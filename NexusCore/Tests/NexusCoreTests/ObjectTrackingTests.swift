import XCTest
@testable import NexusCore

private func det(_ label: String, _ x: Double, _ y: Double, _ w: Double = 0.2, _ h: Double = 0.2,
                 score: Double = 0.8) -> Detection {
    Detection(classIndex: COCO.index(of: label) ?? -1, label: label, score: score,
              box: NRect(x: x, y: y, width: w, height: h))
}

final class ObjectTrackerTests: XCTestCase {

    func testStableIDsOverASequenceAndConfirmation() {
        let tracker = ObjectTracker()
        // 1re image : piste créée mais pas encore confirmée (confirmFrames = 2).
        XCTAssertTrue(tracker.update(detections: [det("cup", 0.30, 0.30), det("mouse", 0.70, 0.60, 0.1, 0.08)], timestamp: 0).isEmpty)
        XCTAssertEqual(tracker.tracks.count, 2)

        var t = 0.0
        for step in 1...12 {
            t += 1.0 / 15
            let dx = Double(step) * 0.008
            // Ordre inversé dans le tableau : les identifiants suivent les objets, pas l'ordre.
            let out = tracker.update(detections: [det("mouse", 0.70 - dx, 0.60, 0.1, 0.08), det("cup", 0.30 + dx, 0.30)], timestamp: t)
            XCTAssertEqual(out.map(\.id), [1, 2])
            XCTAssertEqual(out.first?.label, "cup")
            XCTAssertEqual(out.last?.label, "mouse")
            XCTAssertTrue(out.allSatisfy { $0.isConfirmed && $0.isVisible })
        }
        XCTAssertEqual(tracker.track(id: 1)?.hits, 13)
        XCTAssertEqual(tracker.tracks.count, 2)
    }

    func testClassChangeIsANewTrack() {
        let tracker = ObjectTracker(confirmFrames: 1)
        let first = tracker.update(detections: [det("cup", 0.3, 0.3)], timestamp: 0)
        XCTAssertEqual(first.map(\.id), [1])
        let second = tracker.update(detections: [det("bottle", 0.3, 0.3)], timestamp: 0.1)
        XCTAssertEqual(second.map(\.id), [1, 2])
        XCTAssertEqual(tracker.track(id: 1)?.isVisible, false, "la tasse n'est plus associée")
        XCTAssertEqual(tracker.track(id: 2)?.label, "bottle")
        XCTAssertEqual(tracker.track(id: 1)?.label, "cup", "une piste ne change jamais de classe")
    }

    func testMissedTracksAreKeptThenExpire() {
        let tracker = ObjectTracker(maxMissedTime: 0.7)
        _ = tracker.update(detections: [det("cup", 0.3, 0.3)], timestamp: 0)
        _ = tracker.update(detections: [det("cup", 0.3, 0.3)], timestamp: 0.1)

        let missed = tracker.update(detections: [], timestamp: 0.5)
        XCTAssertEqual(missed.map(\.id), [1], "manquée depuis 0,4 s < 0,7 s : encore renvoyée")
        XCTAssertEqual(missed.first?.isVisible, false)

        let expired = tracker.update(detections: [], timestamp: 0.9)
        XCTAssertTrue(expired.isEmpty)
        XCTAssertNil(tracker.track(id: 1))
        XCTAssertTrue(tracker.tracks.isEmpty)
    }

    func testIDsAreNeverReused() {
        let tracker = ObjectTracker(confirmFrames: 1)
        _ = tracker.update(detections: [det("cup", 0.3, 0.3)], timestamp: 0)
        _ = tracker.update(detections: [], timestamp: 2)                 // la piste 1 expire
        let back = tracker.update(detections: [det("cup", 0.3, 0.3)], timestamp: 2.1)
        XCTAssertEqual(back.map(\.id), [2], "même objet revenu : nouvelle piste, nouvel identifiant")

        tracker.reset()
        XCTAssertTrue(tracker.tracks.isEmpty)
        let afterReset = tracker.update(detections: [det("cup", 0.3, 0.3)], timestamp: 0)
        XCTAssertEqual(afterReset.map(\.id), [3], "reset ne réutilise pas les identifiants")

        // Horloge qui recule : pistes oubliées, identifiants toujours croissants.
        let backwards = tracker.update(detections: [det("cup", 0.3, 0.3)], timestamp: -5)
        XCTAssertEqual(backwards.map(\.id), [4])
    }

    func testBoxIsSmoothedAndFarJumpIsNotAssociated() {
        let tracker = ObjectTracker(iouMatch: 0.25, confirmFrames: 1, smoothing: 0.45)
        _ = tracker.update(detections: [det("cup", 0.30, 0.30)], timestamp: 0)
        // Décalage de 0,1 (IoU = 1/3) : associée, boîte lissée 0,45 × ancienne + 0,55 × nouvelle.
        let moved = tracker.update(detections: [det("cup", 0.40, 0.30, score: 0.6)], timestamp: 0.1)
        XCTAssertEqual(moved.count, 1)
        XCTAssertEqual(moved.first?.box.x ?? 0, 0.45 * 0.30 + 0.55 * 0.40, accuracy: 1e-12)
        XCTAssertEqual(moved.first?.score ?? 0, 0.6, accuracy: 1e-12)
        // Saut lointain (aucun recouvrement) : nouvelle piste.
        let jumped = tracker.update(detections: [det("cup", 0.75, 0.70)], timestamp: 0.2)
        XCTAssertEqual(jumped.map(\.id), [1, 2])
        XCTAssertEqual(tracker.track(id: 1)?.isVisible, false)
    }
}

final class SelectionResolverTests: XCTestCase {
    private func track(_ id: Int, _ label: String, _ x: Double, _ y: Double, _ w: Double, _ h: Double) -> ObjectTrack {
        ObjectTrack(id: id, detection: det(label, x, y, w, h), firstSeen: 0, lastSeen: 0, hits: 3, isConfirmed: true, isVisible: true)
    }

    private lazy var tracks: [ObjectTrack] = [
        track(1, "couch", 0.10, 0.40, 0.80, 0.50),
        track(2, "cup", 0.40, 0.50, 0.10, 0.10),       // posée sur le canapé
        track(3, "person", 0.00, 0.00, 0.30, 0.90),
        track(4, "bottle", 0.70, 0.10, 0.10, 0.15),
    ]

    func testSmallestBoxContainingThePointWins() {
        XCTAssertEqual(SelectionResolver.resolve(point: NPoint(x: 0.45, y: 0.55), tracks: tracks)?.id, 2)
        XCTAssertEqual(SelectionResolver.resolve(point: NPoint(x: 0.60, y: 0.80), tracks: tracks)?.id, 1)
    }

    func testPersonIsExcludedByDefault() {
        // Dans le canapé ET dans la personne : la personne est ignorée.
        XCTAssertEqual(SelectionResolver.resolve(point: NPoint(x: 0.20, y: 0.60), tracks: tracks)?.id, 1)
        // Seulement dans la personne : rien.
        XCTAssertNil(SelectionResolver.resolve(point: NPoint(x: 0.10, y: 0.20), tracks: tracks))
        // Sans exclusion : la personne.
        XCTAssertEqual(SelectionResolver.resolve(point: NPoint(x: 0.10, y: 0.20), tracks: tracks, excluding: [])?.id, 3)
    }

    func testMarginAndRadius() {
        // À 0,02 du bord droit de la bouteille : dans la marge (0,03).
        XCTAssertEqual(SelectionResolver.resolve(point: NPoint(x: 0.82, y: 0.12), tracks: tracks)?.id, 4)
        // À 0,05 : hors marge, mais dans le rayon (0,08) → bord le plus proche.
        XCTAssertEqual(SelectionResolver.resolve(point: NPoint(x: 0.85, y: 0.12), tracks: tracks)?.id, 4)
        // À 0,15 : trop loin.
        XCTAssertNil(SelectionResolver.resolve(point: NPoint(x: 0.95, y: 0.12), tracks: tracks))
        XCTAssertEqual(SelectionResolver.resolve(point: NPoint(x: 0.95, y: 0.12), tracks: tracks, radius: 0.2)?.id, 4)
        XCTAssertNil(SelectionResolver.resolve(point: NPoint(x: 0.5, y: 0.5), tracks: []))
        XCTAssertEqual(SelectionResolver.distance(from: NPoint(x: 0.85, y: 0.12), to: NRect(x: 0.7, y: 0.1, width: 0.1, height: 0.15)),
                       0.05, accuracy: 1e-12)
    }

    func testRectangleSelection() {
        // Rectangle serré autour de la tasse.
        XCTAssertEqual(SelectionResolver.resolve(rect: NRect(x: 0.39, y: 0.49, width: 0.12, height: 0.12), tracks: tracks)?.id, 2)
        // Rectangle plein écran : meilleur IoU hors personne = canapé.
        XCTAssertEqual(SelectionResolver.resolve(rect: .unit, tracks: tracks)?.id, 1)
        // IoU trop faible avec la bouteille, mais son centre est dans le rectangle.
        XCTAssertEqual(SelectionResolver.resolve(rect: NRect(x: 0.6, y: 0.0, width: 0.4, height: 0.4), tracks: tracks)?.id, 4)
        // Rien.
        XCTAssertNil(SelectionResolver.resolve(rect: NRect(x: 0.92, y: 0.92, width: 0.05, height: 0.05), tracks: tracks))
    }
}
