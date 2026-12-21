import XCTest
@testable import NexusCore

/// v0.5 clavier — table des raccourcis du clavier Bluetooth.
final class KeyboardShortcutTableTests: XCTestCase {

    func testEveryCommandHasExactlyOneShortcut() {
        for id in KeyboardCommandID.allCases {
            XCTAssertEqual(KeyboardShortcutTable.entries.filter { $0.id == id }.count, 1, id.rawValue)
        }
        XCTAssertEqual(KeyboardShortcutTable.entries.count, KeyboardCommandID.allCases.count)
    }

    func testNoTwoCommandsShareAKeyCombination() {
        var seen = Set<String>()
        for e in KeyboardShortcutTable.entries {
            let combo = "\(e.modifiers.rawValue)|\(e.key.lowercased())"
            XCTAssertFalse(seen.contains(combo), "doublon : \(e.display)")
            seen.insert(combo)
        }
    }

    func testRequestedShortcutsExist() {
        func check(_ id: KeyboardCommandID, _ key: String, _ mods: KeyboardModifierSet) {
            XCTAssertEqual(KeyboardShortcutTable.lookup(key: key, modifiers: mods), id, "\(mods.symbols)\(key)")
        }
        check(.focusAddress, "l", [.command])
        check(.newWindow, "t", [.command])
        check(.closeWindow, "w", [.command])
        check(.reload, "r", [.command])
        check(.back, "[", [.command])
        check(.forward, "]", [.command])
        check(.escape, KeyboardShortcutEntry.escapeKey, [])
        check(.captions, "c", [.command, .shift])
        check(.readText, "r", [.command, .shift])
        check(.assistant, "A", [.command, .shift])
        XCTAssertNil(KeyboardShortcutTable.lookup(key: "l", modifiers: []))
    }

    func testNoSystemReservedCombination() {
        for e in KeyboardShortcutTable.entries {
            for r in KeyboardShortcutTable.reservedBySystem {
                XCTAssertFalse(e.key.lowercased() == r.key && e.modifiers == r.modifiers, "réservé : \(e.display)")
            }
        }
    }

    func testTypingIsNeverStolen() {
        for e in KeyboardShortcutTable.entries {
            XCTAssertFalse(KeyboardShortcutTable.stealsTyping(e), "touche seule : \(e.display)")
        }
        let bad = KeyboardShortcutEntry(id: .reload, key: "r", modifiers: [.shift], title: "x", group: .browser)
        XCTAssertTrue(KeyboardShortcutTable.stealsTyping(bad))
    }

    func testDiscoverabilityTitlesAndDisplay() {
        for e in KeyboardShortcutTable.entries {
            XCTAssertFalse(e.title.trimmingCharacters(in: .whitespaces).isEmpty, e.id.rawValue)
            XCTAssertLessThanOrEqual(e.title.count, 40, "titre court pour la liste ⌘ : \(e.title)")
            XCTAssertEqual(e.key.count >= 1, true)
        }
        XCTAssertEqual(KeyboardShortcutTable.entry(.captions)?.display, "⇧⌘C")
        XCTAssertEqual(KeyboardShortcutTable.entry(.escape)?.display, "Échap")
        XCTAssertEqual(KeyboardShortcutTable.entry(.back)?.display, "⌘[")
        XCTAssertEqual(KeyboardModifierSet([.command, .shift, .option, .control]).symbols, "⌃⌥⇧⌘")
    }

    func testGroupsCoverAllEntries() {
        let total = KeyboardCommandGroup.allCases.reduce(0) { $0 + KeyboardShortcutTable.entries(in: $1).count }
        XCTAssertEqual(total, KeyboardShortcutTable.entries.count)
        XCTAssertEqual(KeyboardShortcutTable.entries(in: .assistant).map(\.id), [.assistant, .captions, .readText])
    }
}
