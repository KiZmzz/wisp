import XCTest
@testable import HubCore

/// The bar is one ordered list again (PrimoDock calls it `Profile.items`), with
/// `pinnedApps` and `dockStacks` kept as projections so nothing else had to change.
final class DockItemLayoutTests: XCTestCase {
    func testProjectionsReadBackOutOfTheItemList() {
        let items = [DockItem(app: "a"), DockItem(stack: "/tmp"), DockItem(spacer: .small), DockItem(app: "b")]
        XCTAssertEqual(DockLayout.appIDs(items), ["a", "b"])
        XCTAssertEqual(DockLayout.stackPaths(items), ["/tmp"])
        XCTAssertEqual(DockLayout.spacers(items).count, 1)
        XCTAssertEqual(DockLayout.spacers(items).first?.spacer, .small)
    }

    func testReplacingAppsKeepsSpacersAndStacksInPlace() {
        let items = [DockItem(app: "a"), DockItem(spacer: .flex), DockItem(app: "b"), DockItem(stack: "/tmp")]
        let next = DockLayout.replacingApps(items, with: ["x", "y", "z"])
        // The extra app joins the app run rather than landing behind the stack.
        XCTAssertEqual(next.map(\.kind), [.app, .spacer, .app, .app, .stack])
        XCTAssertEqual(DockLayout.appIDs(next), ["x", "y", "z"])
        // The spacer did not move: it is still the second item.
        XCTAssertEqual(next[1].spacer, .flex)
        XCTAssertEqual(DockLayout.stackPaths(next), ["/tmp"])
        XCTAssertEqual(next.last?.kind, .stack)
    }

    func testNewlyPinnedAppLandsBeforeTheStack() {
        let items = [DockItem(app: "a"), DockItem(stack: "/tmp")]
        let next = DockLayout.replacingApps(items, with: ["a", "fresh"])
        XCTAssertEqual(next.map(\.kind), [.app, .app, .stack])
        XCTAssertEqual(DockLayout.appIDs(next), ["a", "fresh"])
    }

    func testRemovingAnAppLeavesTheSpacerBehind() {
        let items = [DockItem(app: "a"), DockItem(spacer: .small), DockItem(app: "b")]
        let next = DockLayout.replacingApps(items, with: ["b"])
        XCTAssertEqual(next.map(\.kind), [.app, .spacer])
        XCTAssertEqual(DockLayout.appIDs(next), ["b"])
    }

    func testReplacingStacksRoundTrips() {
        let items = [DockItem(app: "a"), DockItem(stack: "/one")]
        let next = DockLayout.replacingStacks(items, with: ["/one", "/two"])
        XCTAssertEqual(DockLayout.stackPaths(next), ["/one", "/two"])
        XCTAssertEqual(DockLayout.appIDs(next), ["a"])
        XCTAssertEqual(DockLayout.replacingStacks(next, with: []).map(\.kind), [.app])
    }

    /// A drag carries a bare bundle identifier; the item list keys apps as `app:<bundle>`.
    /// Comparing the two directly is what made icon-to-icon drags a silent no-op.
    func testDragPayloadIsTranslatedIntoAnItemID() {
        XCTAssertEqual(DockLayout.appItemID(for: "com.apple.Safari"), "app:com.apple.Safari")
        XCTAssertEqual(DockLayout.appItemID(for: "app:com.apple.Safari"), "app:com.apple.Safari")

        let items = [DockItem(app: "a"), DockItem(app: "b"), DockItem(app: "c")]
        // The raw payload alone finds nothing…
        XCTAssertEqual(DockLayout.moving(id: "c", before: "a", after: false, into: items).map(\.id), items.map(\.id))
        // …and the translated one actually moves it.
        let moved = DockLayout.moving(id: DockLayout.appItemID(for: "c"), before: DockLayout.appItemID(for: "a"),
                                      after: false, into: items)
        XCTAssertEqual(DockLayout.appIDs(moved), ["c", "a", "b"])
    }

    func testMovingSpacersAndApps() {
        let spacer = DockItem(spacer: .flex)
        let a = DockItem(app: "a"), b = DockItem(app: "b")
        let items = [a, b, spacer]
        let moved = DockLayout.moving(id: spacer.id, before: a.id, after: false, into: items)
        XCTAssertEqual(moved.map(\.id).first, spacer.id)
        XCTAssertEqual(DockLayout.appIDs(moved), ["a", "b"])
        // Moving onto nothing appends.
        let appended = DockLayout.moving(id: a.id, before: nil, after: false, into: items)
        XCTAssertEqual(DockLayout.appIDs(appended), ["b", "a"])
        // A drag that lands on the dragged item itself is a no-op.
        XCTAssertEqual(DockLayout.moving(id: a.id, before: a.id, after: false, into: items).map(\.id), items.map(\.id))
    }

    func testPruningDropsMissingItemsButKeepsSpacers() {
        let items = [DockItem(app: "gone"), DockItem(spacer: .small), DockItem(app: "here"), DockItem(stack: "/missing")]
        let pruned = DockLayout.pruning(items) { $0.kind == .spacer || $0.value == "here" }
        XCTAssertEqual(pruned.map(\.value), [DockSpacer.small.rawValue, "here"])
    }

    func testSpacerTileTypesMatchTheObservedPlistValues() {
        XCTAssertEqual(DockSpacer.small.tileType, "small-spacer-tile")
        XCTAssertEqual(DockSpacer.flex.tileType, "flex-spacer-tile")
        XCTAssertLessThan(DockSpacer.small.width(iconSize: 44), DockSpacer.flex.width(iconSize: 44))
    }

    func testSlotsAreCentredTheWayHStackLaysThemOut() {
        // Widths are now `flex * iconSize + fixed`, so 10 and 20 points are expressed as a
        // share of a 10-point icon plus a fixed remainder.
        let slots = [
            DockBarSlot(id: "a", kind: .tile, flex: 1),
            DockBarSlot(id: "b", kind: .tile, flex: 2),
            DockBarSlot(id: "c", kind: .separator, flex: 0, fixed: 1)
        ]
        let icon = 10.0
        let centers = DockBarLayout.centers(slots, iconSize: icon, spacing: 2, leading: 8)
        XCTAssertEqual(centers[0], 8 + 5, accuracy: 1e-12)
        XCTAssertEqual(centers[1], 8 + 10 + 2 + 10, accuracy: 1e-12)
        XCTAssertEqual(centers[2], 8 + 10 + 2 + 20 + 2 + 0.5, accuracy: 1e-12)
        XCTAssertEqual(DockBarLayout.length(slots, iconSize: icon, spacing: 2, leading: 8), 16 + 31 + 4, accuracy: 1e-12)
        XCTAssertEqual(DockBarLayout.separatorCenters(slots, iconSize: icon, spacing: 2, leading: 8), [centers[2]])
    }

    func testEmptyBarStillHasItsPadding() {
        XCTAssertEqual(DockBarLayout.length([], iconSize: 44, spacing: 2, leading: 8), 16, accuracy: 1e-12)
        XCTAssertTrue(DockBarLayout.centers([], iconSize: 44, spacing: 2, leading: 8).isEmpty)
    }

    /// `DockFit` is what stops the bar overflowing and being clipped at both ends: it
    /// lowers the icon size until everything fits, and never below the floor.
    func testFitShrinksTheBarToTheScreenButNoFurther() {
        let slots = (0..<30).map { DockBarSlot.tile("s\($0)") }
        // 30 icons at 44 pt with 4 pt gaps is about 1440 pt, which does not fit 1200.
        let fitted = DockFit.fittedIconSize(slots: slots, available: 1200, preferred: 44, spacing: 4)
        XCTAssertLessThan(fitted, 44)
        XCTAssertGreaterThan(fitted, DockFit.minimumIconSize)
        XCTAssertLessThanOrEqual(DockBarLayout.length(slots, iconSize: fitted, spacing: 4), 1200 * DockFit.safety + 1e-6)
        // A bar with room to spare keeps the size the user asked for.
        XCTAssertEqual(DockFit.fittedIconSize(slots: (0..<5).map { DockBarSlot.tile("s\($0)") },
                                              available: 1200, preferred: 44, spacing: 4), 44, accuracy: 1e-9)
        // And it stops at the floor rather than shrinking to nothing.
        let hopeless = DockFit.fittedIconSize(slots: (0..<200).map { DockBarSlot.tile("s\($0)") },
                                              available: 400, preferred: 44, spacing: 4)
        XCTAssertEqual(hopeless, DockFit.minimumIconSize, accuracy: 1e-9)
    }

    func testFitAccountsForSpacersAndSeparators() {
        // A small spacer is half an icon; a divider reserves a fixed centered gap.
        let slots = [DockBarSlot.tile("a"), DockBarSlot.spacer("sp", .small), DockBarSlot.separator("sep"), DockBarSlot.tile("b")]
        XCTAssertEqual(slots[1].flex, 0.5, accuracy: 1e-12)
        XCTAssertEqual(slots[2].fixed, DockBarLayout.dividerWidth, accuracy: 1e-12)
        XCTAssertEqual(DockBarLayout.length(slots, iconSize: 40, spacing: 0, leading: 0), 40 + 20 + DockBarLayout.dividerWidth + 40, accuracy: 1e-9)
    }
}

/// The migration path from the two-array preferences file that shipped first.
final class DockItemsPreferenceTests: XCTestCase {
    private func decode(_ json: String) throws -> HubPreferences {
        try JSONDecoder().decode(HubPreferences.self, from: Data(json.utf8))
    }

    func testOldFileWithoutItemsIsRebuiltFromTheFlatArrays() throws {
        let value = try decode(#"{"pinnedApps":["a","b"],"dockStacks":["/tmp/x"]}"#)
        XCTAssertEqual(DockLayout.appIDs(value.dockItems), ["a", "b"])
        XCTAssertEqual(DockLayout.stackPaths(value.dockItems), ["/tmp/x"])
        XCTAssertEqual(value.pinnedApps, ["a", "b"])
        XCTAssertEqual(value.dockStacks, ["/tmp/x"])
    }

    func testItemsWinOverTheProjectionsWhenBothArePresent() throws {
        let json = #"""
        {"dockItems":[{"id":"app:a","kind":"app","value":"a"},{"id":"spacer:1","kind":"spacer","value":"flex"}],
         "pinnedApps":["stale"],"dockStacks":["/stale"]}
        """#
        let value = try decode(json)
        XCTAssertEqual(DockLayout.appIDs(value.dockItems), ["a"])
        XCTAssertEqual(DockLayout.spacers(value.dockItems).first?.spacer, .flex)
    }

    func testSpacersSurviveARoundTrip() throws {
        var value = HubPreferences()
        value.dockItems = [DockItem(app: "a"), DockItem(spacer: .flex), DockItem(app: "b")]
        let data = try JSONEncoder().encode(value)
        let decoded = try JSONDecoder().decode(HubPreferences.self, from: data)
        XCTAssertEqual(decoded.dockItems.map(\.id), value.dockItems.map(\.id))
        XCTAssertEqual(DockLayout.spacers(decoded.dockItems).first?.spacer, .flex)
        // The projection is written too, so the file stays readable.
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(text.contains("\"pinnedApps\":[\"a\",\"b\"]"))
    }

    func testAppearanceDefaultsAndClamping() {
        let value = HubPreferences()
        XCTAssertEqual(value.dockHoverEffect, "magnify")
        XCTAssertEqual(value.dockHoverScale, 1.35, accuracy: 1e-12)
        // 44 * 1.35 = 59.4, inside the 1.0...1.5 clamp PrimoDock uses.
        XCTAssertEqual(value.dockMetrics.magnifiedIconSize, 59.4, accuracy: 1e-9)
        var wild = value
        wild.dockHoverScale = 9
        XCTAssertEqual(wild.dockMetrics.magnifiedIconSize, 44 * 1.5, accuracy: 1e-9)
        wild.dockCornerScale = 5
        XCTAssertEqual(wild.dockMetrics.cornerRadius, 44 * 0.6, accuracy: 1e-9)
        wild.dockEdgeGap = 99
        XCTAssertEqual(wild.dockMetrics.bottomMargin, 24, accuracy: 1e-9)
    }

    /// The glass has to be exactly its tiles plus its own padding, or the scroll view
    /// inside it is shorter than its content and clips the icons.
    func testBarHeightMatchesTheTilesItContains() {
        for icon in [32.0, 41.3, 64.0, 96.0] {
            for reflections in [false, true] {
                var value = HubPreferences()
                value.dockIconSize = icon
                value.dockReflections = reflections
                XCTAssertEqual(value.dockMetrics.barHeight,
                               DockBarLayout.barHeight(iconSize: icon, reflections: reflections),
                               accuracy: 1e-9, "icon \(icon) reflections \(reflections)")
            }
        }
    }

    /// A magnified icon grows upward past the top of the bar. The window is deliberately
    /// taller than the bar so it has somewhere to go — this is the invariant that keeps it
    /// from being clipped by the panel edge.
    func testWindowLeavesRoomForTheMagnifiedIcon() {
        for icon in [32.0, 41.3, 64.0, 96.0] {
            for scale in [1.0, 1.35, 1.5] {
                for reflections in [false, true] {
                    var value = HubPreferences()
                    value.dockIconSize = icon
                    value.dockHoverScale = scale
                    value.dockReflections = reflections
                    let m = value.dockMetrics
                    // Where the top of the grown icon lands, measured from the window's
                    // bottom: the bar's margin, its padding, the indicator room, the icon.
                    let top = m.bottomMargin + DockBarLayout.padding + DockBarLayout.indicatorRoom + m.magnifiedIconSize
                    XCTAssertLessThanOrEqual(top, m.windowHeight,
                                             "icon \(icon) scale \(scale) would clip")
                }
            }
        }
    }

    func testDisabledHoverEffectLeavesTheBarFlat() {
        var value = HubPreferences()
        value.dockHoverEffect = "none"
        XCTAssertFalse(value.dockMetrics.magnifies)
        XCTAssertEqual(value.dockMetrics.magnifiedIconSize, value.dockMetrics.iconSize, accuracy: 1e-12)
    }
}
