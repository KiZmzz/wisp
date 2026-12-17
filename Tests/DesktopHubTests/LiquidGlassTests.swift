import XCTest
@testable import DesktopHub
@testable import HubCore

final class LiquidGlassTests: XCTestCase {
    func testLiquidGlassPreferenceRoundTripAndBackwardCompatibility() throws {
        for style in LiquidGlassStyle.allCases {
            var prefs = HubPreferences()
            prefs.liquidGlassStyle = style
            let data = try JSONEncoder().encode(prefs)
            let decoded = try JSONDecoder().decode(HubPreferences.self, from: data)
            XCTAssertEqual(decoded.liquidGlassStyle, style)
        }

        // Legacy preferences JSON without `liquidGlassStyle` defaults cleanly to `.system`.
        let legacyJSON = #"{"language":"zh-Hans"}"#.data(using: .utf8)!
        let legacy = try JSONDecoder().decode(HubPreferences.self, from: legacyJSON)
        XCTAssertEqual(legacy.liquidGlassStyle, .system)

        // Unknown value from a future build falls back to `.system` without breaking decode.
        let futureJSON = #"{"language":"en","liquidGlassStyle":"crystal"}"#.data(using: .utf8)!
        let future = try JSONDecoder().decode(HubPreferences.self, from: futureJSON)
        XCTAssertEqual(future.liquidGlassStyle, .system)
        XCTAssertEqual(future.language, "en")
    }

    func testLiquidGlassResolutionMatrix() {
        XCTAssertTrue(LiquidGlassAppearance.resolveIsClear(preference: .clear, systemTintAmount: 1.0, reduceTransparency: false))
        XCTAssertFalse(LiquidGlassAppearance.resolveIsClear(preference: .clear, systemTintAmount: 0.0, reduceTransparency: true))
        XCTAssertFalse(LiquidGlassAppearance.resolveIsClear(preference: .clear, systemTintAmount: 0.0, reduceTransparency: false, forceRegular: true))

        XCTAssertFalse(LiquidGlassAppearance.resolveIsClear(preference: .frosted, systemTintAmount: 0.0, reduceTransparency: false))
        XCTAssertFalse(LiquidGlassAppearance.resolveIsClear(preference: .frosted, systemTintAmount: 0.0, reduceTransparency: true))

        XCTAssertTrue(LiquidGlassAppearance.resolveIsClear(preference: .system, systemTintAmount: 0.0, reduceTransparency: false))
        XCTAssertFalse(LiquidGlassAppearance.resolveIsClear(preference: .system, systemTintAmount: 0.5, reduceTransparency: false))
        XCTAssertFalse(LiquidGlassAppearance.resolveIsClear(preference: .system, systemTintAmount: 0.0, reduceTransparency: true))
    }

    func testSettingsSearchFindsLiquidGlass() {
        for query in ["液态玻璃", "磨砂", "透明", "liquid glass", "frosted"] {
            let matches = SettingsCatalog.allGroups.filter { $0.page.matches(query) }
            XCTAssertFalse(matches.isEmpty, "Expected settings search to match '\(query)'")
        }
    }

    func testDockGlassFrostRoundTripAndContinuousRecipe() throws {
        var prefs = HubPreferences()
        prefs.dockGlassFrost = 0.35
        let data = try JSONEncoder().encode(prefs)
        let decoded = try JSONDecoder().decode(HubPreferences.self, from: data)
        XCTAssertEqual(decoded.dockGlassFrost, 0.35, accuracy: 0.0001)

        // Legacy frosted preference without `dockGlassFrost` migrates to 1.0.
        let legacyFrosted = #"{"liquidGlassStyle":"frosted"}"#.data(using: .utf8)!
        let migrated = try JSONDecoder().decode(HubPreferences.self, from: legacyFrosted)
        XCTAssertEqual(migrated.dockGlassFrost, 1.0, accuracy: 0.0001)

        // Continuous recipe: 0.0 is ultra-clear, 0.64 stays clear, 0.65+ transitions to regular frosted.
        let ultraClear = DockGlassRecipe.resolve(frost: 0.0, opacity: 1.0, reduceTransparency: false)
        XCTAssertEqual(ultraClear.style, .clear)
        XCTAssertEqual(ultraClear.plateAlpha, 0.22, accuracy: 0.01)
        XCTAssertFalse(ultraClear.showsShadow)

        let midClear = DockGlassRecipe.resolve(frost: 0.325, opacity: 1.0, reduceTransparency: false)
        XCTAssertEqual(midClear.style, .clear)
        XCTAssertGreaterThan(midClear.plateAlpha, ultraClear.plateAlpha)
        XCTAssertLessThan(midClear.plateAlpha, 1.0)

        let frosted = DockGlassRecipe.resolve(frost: 1.0, opacity: 1.0, reduceTransparency: false)
        XCTAssertEqual(frosted.style, .regular)
        XCTAssertEqual(frosted.plateAlpha, 1.0, accuracy: 0.01)
        XCTAssertTrue(frosted.showsShadow)

        // Accessibility Reduce Transparency always overrides to regular at full opacity.
        let reduced = DockGlassRecipe.resolve(frost: 0.0, opacity: 1.0, reduceTransparency: true)
        XCTAssertEqual(reduced.style, .regular)
        XCTAssertEqual(reduced.plateAlpha, 1.0, accuracy: 0.01)
    }
}
