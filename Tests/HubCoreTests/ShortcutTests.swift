import XCTest
@testable import HubCore

final class ShortcutTests: XCTestCase {
    // MARK: - Shipped bindings

    func testDefaultBindingsMatchTheDocumentedShortcuts() {
        XCTAssertEqual(HubPreferences().shortcut(.launcher).display, "⌃⌥Space")
        XCTAssertEqual(HubPreferences().shortcut(.switcher).display, "⌃⌥⇥")
        XCTAssertEqual(HubPreferences().shortcut(.captureArea).display, "⌃⌥4")
        XCTAssertEqual(HubPreferences().shortcut(.recordToggle).display, "⌃⌥5")
        XCTAssertEqual(HubPreferences().shortcut(.tileLeft).display, "⌃⌥←")
        XCTAssertEqual(HubPreferences().shortcut(.tileRight).display, "⌃⌥→")
    }

    func testOptInActionsShipUnbound() {
        for action in [ShortcutAction.captureWindow, .captureScreen, .pickColor, .openSettings] {
            XCTAssertFalse(HubPreferences().shortcut(action).isBound, "\(action) should ship unbound")
        }
    }

    func testKeyCodesMatchCarbonVirtualKeys() {
        // Values asserted against kVK_* from Carbon's Events.h.
        XCTAssertEqual(KeyCode.space, 49); XCTAssertEqual(KeyCode.tab, 48)
        XCTAssertEqual(KeyCode.four, 21); XCTAssertEqual(KeyCode.five, 23)
        XCTAssertEqual(KeyCode.leftArrow, 123); XCTAssertEqual(KeyCode.rightArrow, 124)
        XCTAssertEqual(KeyCode.escape, 53); XCTAssertEqual(KeyCode.delete, 51)
        XCTAssertEqual(KeyCode.f1, 122); XCTAssertEqual(KeyCode.f20, 90)
        XCTAssertEqual(ShortcutModifiers.command.rawValue, 256)
        XCTAssertEqual(ShortcutModifiers.shift.rawValue, 512)
        XCTAssertEqual(ShortcutModifiers.option.rawValue, 2048)
        XCTAssertEqual(ShortcutModifiers.control.rawValue, 4096)
    }

    func testModifierGlyphsFollowAppleOrder() {
        let combo = KeyCombo(keyCode: KeyCode.k, modifiers: [.command, .shift, .option, .control])
        XCTAssertEqual(combo.display, "⌃⌥⇧⌘K")
        XCTAssertEqual(KeyCombo(keyCode: KeyCode.space, modifiers: [.command]).display, "⌘Space")
    }

    // MARK: - Validation

    func testModifierFreeCombinationIsRejectedForTypingKeysButAllowedForFunctionKeys() {
        XCTAssertFalse(KeyCombo(keyCode: KeyCode.a, modifiers: []).isUsable)
        XCTAssertTrue(KeyCombo(keyCode: KeyCode.f6, modifiers: []).isUsable)
        XCTAssertTrue(KeyCombo(keyCode: KeyCode.a, modifiers: [.control]).isUsable)
    }

    func testModifierKeyAloneCanNeverBeBound() {
        let combo = KeyCombo(keyCode: KeyCode.leftArrow, modifiers: [.command, .control])
        XCTAssertTrue(combo.isUsable)
        XCTAssertFalse(KeyCombo(keyCode: 56, modifiers: [.shift]).isUsable, "shift itself is not a key")
        XCTAssertFalse(KeyCombo.none.isUsable)
        XCTAssertEqual(KeyCombo.none.display, "")
    }

    // MARK: - Preferences

    func testOverridesRoundTripAndUnbindingIsStored() throws {
        var preferences = HubPreferences()
        preferences.setShortcut(.launcher, to: KeyCombo(keyCode: KeyCode.l, modifiers: [.command, .option]))
        preferences.setShortcut(.tileLeft, to: .none)
        let data = try JSONEncoder().encode(preferences)
        let restored = try JSONDecoder().decode(HubPreferences.self, from: data)
        XCTAssertEqual(restored.shortcut(.launcher).display, "⌥⌘L")
        XCTAssertFalse(restored.shortcut(.tileLeft).isBound, "an explicitly cleared shortcut stays cleared")
        XCTAssertTrue(restored.isCustomized(.tileLeft))
    }

    func testResetReturnsTheActionToItsShippedBinding() {
        var preferences = HubPreferences()
        preferences.setShortcut(.switcher, to: KeyCombo(keyCode: KeyCode.j, modifiers: [.command]))
        XCTAssertTrue(preferences.isCustomized(.switcher))
        preferences.resetShortcut(.switcher)
        XCTAssertFalse(preferences.isCustomized(.switcher))
        XCTAssertEqual(preferences.shortcut(.switcher).display, "⌃⌥⇥")
    }

    /// The settings file on disk has no `shortcuts` key. Decoding it must keep
    /// every existing value instead of resetting the user to factory defaults.
    func testPreferenceFileFromAnEarlierBuildKeepsItsValues() throws {
        let legacy = """
        {"language":"en","enabled":["capture"],"dockEdge":"left","dockIconSize":56,"previews":true,"scrollSpeed":2.5,"excludedApps":["com.acme.editor"]}
        """
        let preferences = try JSONDecoder().decode(HubPreferences.self, from: Data(legacy.utf8))
        XCTAssertEqual(preferences.language, "en")
        XCTAssertEqual(preferences.enabled, [.capture])
        XCTAssertEqual(preferences.dockEdge, "left")
        XCTAssertEqual(preferences.dockIconSize, 56)
        XCTAssertTrue(preferences.previews)
        XCTAssertEqual(preferences.scrollSpeed, 2.5)
        XCTAssertEqual(preferences.excludedApps, ["com.acme.editor"])
        // Absent keys fall back to the shipped defaults.
        XCTAssertEqual(preferences.layoutGap, 8)
        XCTAssertTrue(preferences.smoothScroll)
        XCTAssertEqual(preferences.shortcut(.launcher).display, "⌃⌥Space")
    }

    func testOneCorruptFieldDoesNotDiscardTheRest() throws {
        let damaged = """
        {"language":"en","dockIconSize":"huge","dockAutoHide":true,"shortcuts":{"launcher":{"keyCode":49,"modifiers":6144}}}
        """
        let preferences = try JSONDecoder().decode(HubPreferences.self, from: Data(damaged.utf8))
        XCTAssertEqual(preferences.dockIconSize, 44, "wrong type falls back to the default")
        XCTAssertEqual(preferences.language, "en")
        XCTAssertTrue(preferences.dockAutoHide)
        XCTAssertEqual(preferences.shortcut(.launcher).display, "⌃⌥Space")
    }

    func testUnknownKeysAreIgnored() throws {
        let future = #"{"language":"en","someFutureFlag":true}"#
        let preferences = try JSONDecoder().decode(HubPreferences.self, from: Data(future.utf8))
        XCTAssertEqual(preferences.language, "en")
    }

    func testPreferencesEqualitySeesShortcutChanges() {
        var preferences = HubPreferences()
        let before = preferences
        preferences.setShortcut(.captureArea, to: KeyCombo(keyCode: KeyCode.nine, modifiers: [.control]))
        XCTAssertNotEqual(preferences, before)
    }

    // MARK: - Conflict inspection

    func testActiveListFollowsModuleSwitches() {
        var preferences = HubPreferences()
        preferences.enabled.subtract([.layout, .capture])
        let active = ShortcutInspector.active(preferences).map(\.action)
        XCTAssertTrue(active.contains(.launcher))
        XCTAssertFalse(active.contains(.tileLeft), "a disabled module releases its keys")
        XCTAssertFalse(active.contains(.captureArea))
        XCTAssertFalse(active.contains(.openSettings), "an unbound action is not registered")
    }

    func testDuplicateBindingIsReportedOncePerPair() {
        var preferences = HubPreferences()
        preferences.setShortcut(.captureWindow, to: KeyCombo(keyCode: KeyCode.four, modifiers: [.control, .option]))
        let conflicts = ShortcutInspector.conflicts(preferences)
        XCTAssertEqual(conflicts.count, 1)
        XCTAssertEqual(conflicts.first?.kind, .duplicate)
        XCTAssertEqual(conflicts.first?.action, .captureWindow)
        XCTAssertEqual(conflicts.first?.other, .captureArea)
        XCTAssertTrue(conflicts.first?.message(english: false).contains("⌃⌥4") == true)
    }

    func testDisabledModuleCannotCauseADuplicateWarning() {
        var preferences = HubPreferences()
        preferences.enabled.remove(.capture)
        preferences.setShortcut(.captureWindow, to: KeyCombo(keyCode: KeyCode.four, modifiers: [.control, .option]))
        XCTAssertTrue(ShortcutInspector.conflicts(preferences).isEmpty)
    }

    func testModifierFreeBindingIsFlagged() {
        var preferences = HubPreferences()
        preferences.setShortcut(.openSettings, to: KeyCombo(keyCode: KeyCode.a, modifiers: []))
        let conflicts = ShortcutInspector.conflicts(preferences)
        XCTAssertEqual(conflicts.map(\.kind), [.modifierRequired])
    }

    func testDistinctBindingsReportNoConflict() {
        var preferences = HubPreferences()
        preferences.setShortcut(.captureWindow, to: KeyCombo(keyCode: KeyCode.six, modifiers: [.control, .option]))
        preferences.setShortcut(.openSettings, to: KeyCombo(keyCode: KeyCode.f6, modifiers: []))
        XCTAssertTrue(ShortcutInspector.conflicts(preferences).isEmpty)
    }

    func testSystemReservedCombinationIsFlagged() {
        var preferences = HubPreferences()
        preferences.setShortcut(.openSettings, to: KeyCombo(keyCode: KeyCode.q, modifiers: [.command]))
        let conflicts = ShortcutInspector.conflicts(preferences)
        XCTAssertEqual(conflicts.map(\.kind), [.reserved])
        XCTAssertTrue(conflicts.first?.message(english: false).contains("⌘Q") == true)
    }

    func testReservedCheckOnlyCoversTheUnambiguousSystemCombinations() {
        XCTAssertTrue(KeyCombo(keyCode: KeyCode.q, modifiers: [.command]).isReservedBySystem)
        XCTAssertTrue(KeyCombo(keyCode: KeyCode.space, modifiers: [.command]).isReservedBySystem)
        XCTAssertTrue(KeyCombo(keyCode: KeyCode.tab, modifiers: [.command]).isReservedBySystem)
        XCTAssertFalse(KeyCombo(keyCode: KeyCode.q, modifiers: [.command, .shift]).isReservedBySystem)
        XCTAssertFalse(KeyCombo(keyCode: KeyCode.q, modifiers: [.control, .option]).isReservedBySystem)
        XCTAssertFalse(KeyCombo(keyCode: KeyCode.space, modifiers: [.control, .option]).isReservedBySystem)
    }
}
