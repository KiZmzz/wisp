import XCTest
import AppKit
import SwiftUI
@testable import DesktopHub

/// In-process event doubles exercise our window dispatch. No events are posted to macOS.
private final class LauncherTestEvent: NSEvent {
    var kind: NSEvent.EventType = .scrollWheel
    var movement = -60.0
    var verticalMovement = 0.0
    var eventPhase: NSEvent.Phase = []
    var precise = false
    var time = 1.0
    override var type: NSEvent.EventType { kind }
    override var deltaX: CGFloat { movement }
    override var deltaY: CGFloat { 0 }
    override var scrollingDeltaX: CGFloat { movement }
    override var scrollingDeltaY: CGFloat { verticalMovement }
    override var phase: NSEvent.Phase { eventPhase }
    override var momentumPhase: NSEvent.Phase { [] }
    override var hasPreciseScrollingDeltas: Bool { precise }
    override var timestamp: TimeInterval { time }
    override var window: NSWindow? { nil }
}

final class LauncherInputTests: XCTestCase {
    func testPagingAnimatesOneTrackAndReusesExistingPageContent() async {
        let changed = expectation(description: "Compositor slide completes")
        let pair = await MainActor.run { () -> (KeyPanel, ClassicPagingSurface<Text, Int>, () -> Int) in
            _ = NSApplication.shared
            let panel = KeyPanel(contentRect: .init(x: 0, y: 0, width: 1000, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false
            let surface = ClassicPagingSurface<Text, Int>(frame: .init(x: 0, y: 0, width: 1000, height: 600))
            panel.contentView = surface
            var builds = 0
            surface.update(page: 0, count: 4, revision: 0, selection: { page in
                XCTAssertEqual(page, 1); changed.fulfill()
            }, content: { builds += 1; return Text("Page \($0)") })
            let track = surface.subviews[0]
            XCTAssertEqual(builds, 1, "First reveal should construct only the current page")
            let frames = track.subviews.map(\.frame)
            panel.sendEvent(LauncherTestEvent())
            XCTAssertTrue(frames.allSatisfy { old in track.subviews.contains { $0.frame == old } }, "Animation must not move hosting view frames")
            XCTAssertEqual(builds, 2)
            return (panel, surface, { builds })
        }
        await fulfillment(of: [changed], timeout: 3)
        await MainActor.run {
            XCTAssertEqual(pair.2(), 3, "Only the newly adjacent page should be built")
            XCTAssertEqual(pair.1.subviews[0].subviews.count, 3)
            pair.1.stop(); pair.0.close()
        }
    }
    func testShortMouseDragHeldStillBeforeReleaseSnapsBack() async throws {
        let changed = expectation(description: "Held short drag snaps back")
        let pair = await MainActor.run { () -> (KeyPanel, ClassicPagingSurface<Text, Int>) in
            _ = NSApplication.shared
            let panel = KeyPanel(contentRect: .init(x: 0, y: 0, width: 1000, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false
            let surface = ClassicPagingSurface<Text, Int>(frame: .init(x: 0, y: 0, width: 1000, height: 600))
            panel.contentView = surface
            surface.update(page: 0, count: 3, revision: 0, selection: { page in
                XCTAssertEqual(page, 0); changed.fulfill()
            }, content: { Text("Page \($0)") })
            panel.dragLauncherBackground(translation: .init(width: -20, height: 0), ended: false)
            return (panel, surface)
        }
        try await Task.sleep(for: .milliseconds(180))
        await MainActor.run { pair.0.dragLauncherBackground(translation: .init(width: -20, height: 0), ended: true) }
        await fulfillment(of: [changed], timeout: 3)
        await MainActor.run { pair.1.stop(); pair.0.close() }
    }
    func testShortMouseFlickPreservesVelocityOnUnchangedMouseUp() async {
        let changed = expectation(description: "Short flick advances despite unchanged mouse-up")
        let pair = await MainActor.run { () -> (KeyPanel, ClassicPagingSurface<Text, Int>) in
            _ = NSApplication.shared
            let panel = KeyPanel(contentRect: .init(x: 0, y: 0, width: 1000, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false
            let surface = ClassicPagingSurface<Text, Int>(frame: .init(x: 0, y: 0, width: 1000, height: 600))
            panel.contentView = surface
            surface.update(page: 0, count: 3, revision: 0, selection: { page in
                XCTAssertEqual(page, 1); changed.fulfill()
            }, content: { Text("Page \($0)") })
            panel.dragLauncherBackground(translation: .init(width: -20, height: 0), ended: false)
            panel.dragLauncherBackground(translation: .init(width: -20, height: 0), ended: true)
            return (panel, surface)
        }
        await fulfillment(of: [changed], timeout: 3)
        await MainActor.run { pair.1.stop(); pair.0.close() }
    }
    func testZeroDeltaTouchDownDoesNotLockVerticalGestureToHorizontalAxis() async {
        let changed = expectation(description: "Vertical movement after zero-delta touch-down uses vertical threshold")
        let pair = await MainActor.run { () -> (KeyPanel, ClassicPagingSurface<Text, Int>) in
            _ = NSApplication.shared
            let panel = KeyPanel(contentRect: .init(x: 0, y: 0, width: 1000, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false
            let surface = ClassicPagingSurface<Text, Int>(frame: .init(x: 0, y: 0, width: 1000, height: 600))
            panel.contentView = surface
            surface.update(page: 0, count: 3, revision: 0, selection: { page in
                XCTAssertEqual(page, 1); changed.fulfill()
            }, content: { Text("Page \($0)") })
            let event = LauncherTestEvent(); event.precise = true; event.movement = 0
            event.eventPhase = .began; panel.sendEvent(event)
            event.eventPhase = .changed; event.verticalMovement = -12; event.time = 1.5; panel.sendEvent(event)
            event.eventPhase = .ended; event.verticalMovement = 0; event.time = 1.6; panel.sendEvent(event)
            return (panel, surface)
        }
        await fulfillment(of: [changed], timeout: 3)
        await MainActor.run { pair.1.stop(); pair.0.close() }
    }
    func testHidingWindowCancelsGestureButKeepsInputRouteForReuse() async {
        let noSelection = expectation(description: "Hidden gesture must not finish later")
        noSelection.isInverted = true
        let pair = await MainActor.run { () -> (KeyPanel, ClassicPagingSurface<Text, Int>) in
            _ = NSApplication.shared
            let panel = KeyPanel(contentRect: .init(x: 0, y: 0, width: 1000, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false
            let surface = ClassicPagingSurface<Text, Int>(frame: .init(x: 0, y: 0, width: 1000, height: 600))
            panel.contentView = surface
            surface.update(page: 0, count: 3, revision: 0, selection: { _ in noSelection.fulfill() }, content: { Text("Page \($0)") })
            let event = LauncherTestEvent(); event.precise = true; event.eventPhase = .began
            panel.sendEvent(event)
            panel.orderOut(nil)
            XCTAssertNotNil(panel.launcherInputOwner)
            return (panel, surface)
        }
        await fulfillment(of: [noSelection], timeout: 0.4)
        await MainActor.run { pair.1.stop(); pair.0.close() }
    }
    func testBackgroundMouseDragThroughWindowAdvancesOnePage() async {
        let changed = expectation(description: "Background mouse drag advances one page")
        let pair = await MainActor.run { () -> (KeyPanel, ClassicPagingSurface<Text, Int>) in
            _ = NSApplication.shared
            let panel = KeyPanel(contentRect: .init(x: 0, y: 0, width: 1000, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false
            let surface = ClassicPagingSurface<Text, Int>(frame: .init(x: 0, y: 0, width: 1000, height: 600))
            panel.contentView = surface
            surface.update(page: 0, count: 3, revision: 0, selection: { page in
                XCTAssertEqual(page, 1); changed.fulfill()
            }, content: { Text("Page \($0)") })
            panel.dragLauncherBackground(translation: .init(width: -20, height: 1), ended: false)
            panel.dragLauncherBackground(translation: .init(width: -100, height: 2), ended: true)
            return (panel, surface)
        }
        await fulfillment(of: [changed], timeout: 3)
        await MainActor.run { pair.1.stop(); pair.0.close() }
    }
    func testWindowDispatchesScrollAndSwipeWithoutDependingOnEventWindow() async {
        await MainActor.run {
            _ = NSApplication.shared
            let panel = KeyPanel(contentRect: .init(x: 0, y: 0, width: 1000, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false
            var received: [NSEvent.EventType] = []
            panel.claimLauncherInput(owner: UUID()) { received.append($0.type) }
            let event = LauncherTestEvent()
            panel.sendEvent(event)
            event.kind = .swipe; panel.sendEvent(event)
            XCTAssertEqual(received, [.scrollWheel, .swipe])
            panel.close()
        }
    }
    func testOutgoingFolderSurfaceCannotUnregisterReplacement() async {
        await MainActor.run {
            _ = NSApplication.shared
            let panel = KeyPanel(contentRect: .init(x: 0, y: 0, width: 1000, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false
            let old = UUID(), current = UUID()
            var received = 0
            panel.claimLauncherInput(owner: old) { _ in XCTFail("Old handler must not receive events") }
            panel.claimLauncherInput(owner: current) { _ in received += 1 }
            panel.releaseLauncherInput(owner: old)
            panel.sendEvent(LauncherTestEvent())
            XCTAssertEqual(received, 1)
            XCTAssertEqual(panel.launcherInputOwner, current)
            panel.releaseLauncherInput(owner: current)
            XCTAssertNil(panel.launcherInputOwner)
            panel.close()
        }
    }
    func testScrollThroughWindowActuallyChangesNativePagerSelection() async {
        let changed = expectation(description: "Scroll advances the native pager")
        let pair = await MainActor.run { () -> (KeyPanel, ClassicPagingSurface<Text, Int>) in
            _ = NSApplication.shared
            let panel = KeyPanel(contentRect: .init(x: 0, y: 0, width: 1000, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false
            let surface = ClassicPagingSurface<Text, Int>(frame: .init(x: 0, y: 0, width: 1000, height: 600))
            panel.contentView = surface
            surface.update(page: 0, count: 3, revision: 0, selection: { page in
                XCTAssertEqual(page, 1); changed.fulfill()
            }, content: { Text("Page \($0)") })
            XCTAssertNotNil(panel.launcherInputOwner)
            panel.sendEvent(LauncherTestEvent())
            return (panel, surface)
        }
        await fulfillment(of: [changed], timeout: 3)
        await MainActor.run { pair.1.stop(); pair.0.close() }
    }
    func testPhasedTrackpadGestureThroughWindowAdvancesOnePage() async {
        let changed = expectation(description: "Phased horizontal gesture advances one page")
        let pair = await MainActor.run { () -> (KeyPanel, ClassicPagingSurface<Text, Int>) in
            _ = NSApplication.shared
            let panel = KeyPanel(contentRect: .init(x: 0, y: 0, width: 1000, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false
            let surface = ClassicPagingSurface<Text, Int>(frame: .init(x: 0, y: 0, width: 1000, height: 600))
            panel.contentView = surface
            surface.update(page: 0, count: 3, revision: 0, selection: { page in
                XCTAssertEqual(page, 1); changed.fulfill()
            }, content: { Text("Page \($0)") })
            let event = LauncherTestEvent(); event.precise = true
            event.eventPhase = .began; event.movement = 0; panel.sendEvent(event)
            event.eventPhase = .changed; event.movement = -80; event.time = 1.02; panel.sendEvent(event)
            event.eventPhase = .ended; event.movement = 0; event.time = 1.03; panel.sendEvent(event)
            return (panel, surface)
        }
        await fulfillment(of: [changed], timeout: 3)
        await MainActor.run { pair.1.stop(); pair.0.close() }
    }
}
