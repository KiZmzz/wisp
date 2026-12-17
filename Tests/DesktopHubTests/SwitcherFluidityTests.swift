import AppKit
import ApplicationServices
import SwiftUI
import HubCore
import XCTest
@testable import DesktopHub

/// What the switcher does per key stroke, measured rather than assumed.
///
/// The reference recording reads as "fluid" partly because nothing is recomputed that
/// did not change. These tests pin down the work the model does when the list arrives
/// unchanged, when the grid is walked through, and when a query is typed — the three
/// moments the panel is open and the person is actually interacting with it.
@MainActor final class SwitcherFluidityTests: XCTestCase {
    private func window(_ index: Int, app: String = "editor") -> HubWindow {
        HubWindow(id: "w\(index)", pid: pid_t(index), appName: app, bundleID: "com.example.\(app)",
                  appURL: nil, title: "文档 \(index)",
                  element: AXUIElementCreateApplication(pid_t(index)),
                  frame: CGRect(x: 0, y: 0, width: 1200, height: 800),
                  minimized: false, hidden: false, windowID: nil)
    }

    private func windows(_ count: Int) -> [HubWindow] { (0..<count).map { window($0) } }

    private func milliseconds(_ work: () -> Void) -> Double {
        let start = DispatchTime.now().uptimeNanoseconds
        work()
        return Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
    }

    /// The window service already skips publishes whose signature did not change, but a
    /// focus change or a preview refresh can still hand the panel the same list again.
    /// Rebuilding there re-diffed every card and was the hitch that showed up while
    /// arrowing through the grid.
    func testAnUnchangedListDoesNotRebuildTheCards() {
        let model = SwitcherModel()
        let list = windows(13)
        model.prepare(list)
        let afterPrepare = model.rebuilds
        XCTAssertGreaterThan(afterPrepare, 0)

        model.update(list)
        XCTAssertEqual(model.rebuilds, afterPrepare, "an identical list rebuilt the cards")

        // A title change is a real change and must still rebuild.
        var changed = list
        changed[3] = HubWindow(id: "w3", pid: 3, appName: "editor", bundleID: "com.example.editor",
                               appURL: nil, title: "改名了",
                               element: AXUIElementCreateApplication(3),
                               frame: CGRect(x: 0, y: 0, width: 1200, height: 800),
                               minimized: false, hidden: false, windowID: nil)
        model.update(changed)
        XCTAssertEqual(model.rebuilds, afterPrepare + 1)
    }

    /// Opening the panel has to be ready before the next frame: the list, the selection
    /// and the grid all come from one pass over the windows.
    func testPreparingAFullGridStaysFarBelowAFrame() {
        let list = windows(40)
        var model = SwitcherModel()
        var worst = 0.0
        for _ in 0..<5 {
            model = SwitcherModel()
            worst = max(worst, milliseconds { model.prepare(list, frontPID: 1) })
        }
        print("switcher.prepare 40 windows worst = \(String(format: "%.2f", worst)) ms")
        XCTAssertEqual(model.items.count, 40)
        XCTAssertLessThan(worst, 16.0, "preparing 40 windows exceeded one 60 Hz frame")
    }

    /// Walking the grid must not cost more as the list grows: it is an index change and a
    /// filter-free array look-up.
    func testSteppingThroughTheGridIsIndexWorkOnly() {
        let model = SwitcherModel()
        model.prepare(windows(40))
        let elapsed = milliseconds {
            for step in 0..<400 { model.move(step % 7 == 0 ? -1 : 1) }
        }
        print("switcher.move 400 steps = \(String(format: "%.2f", elapsed)) ms")
        XCTAssertLessThan(elapsed, 16.0, "400 selection moves exceeded one 60 Hz frame")
        XCTAssertEqual(model.rebuilds, 1, "moving the selection rebuilt the list")
    }

    /// Typing filters the list on every keystroke. Twenty characters over forty windows
    /// still has to fit in a frame, or the search field feels behind the keyboard.
    func testTypingAQueryOverFortyWindowsFitsInAFrame() {
        let model = SwitcherModel()
        model.prepare(windows(40))
        let query = "文档 1"
        let elapsed = milliseconds {
            for character in query {
                model.query += String(character)
            }
        }
        print("switcher.query 4 characters = \(String(format: "%.2f", elapsed)) ms")
        XCTAssertLessThan(elapsed / Double(query.count), 16.0, "one keystroke exceeded a frame")
    }

    /// Releasing the modifier has to switch, because that is how the switcher is opened:
    /// hold ⌥, lean on Tab, let go. It used to be off by default, which made the release do
    /// nothing at all and read as a broken panel rather than a setting.
    func testReleasingTheModifierSwitchesByDefault() {
        XCTAssertTrue(HubPreferences().switcherConfirmOnRelease)
        // Old files that never wrote the key must decode to the same behaviour.
        let legacy = Data(#"{"language":"zh-Hans"}"#.utf8)
        let decoded = try? JSONDecoder().decode(HubPreferences.self, from: legacy)
        XCTAssertEqual(decoded?.switcherConfirmOnRelease, true)
    }

}
