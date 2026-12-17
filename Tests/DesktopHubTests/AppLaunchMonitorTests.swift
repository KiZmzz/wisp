import XCTest
import AppKit
@testable import DesktopHub

final class AppLaunchMonitorTests: XCTestCase {
    @MainActor func testRepeatedProcessWrappersAndCompletionCleanupDoNotInstallKVO() throws {
        let monitor = AppLaunchMonitor(); defer { monitor.stop() }
        // An XCTest command-line process is not necessarily registered with
        // LaunchServices. Use an existing process wrapper without launching apps.
        let process = NSWorkspace.shared.runningApplications.first ?? NSRunningApplication.current
        let pid = process.processIdentifier
        for _ in 0..<100 {
            monitor.clear("test.process")
            let ticket = try XCTUnwrap(monitor.begin("test.process"))
            for _ in 0..<4 {
                let wrapper = NSRunningApplication(processIdentifier: pid) ?? process
                monitor.opened("test.process", ticket: ticket, app: wrapper, error: nil)
            }
            monitor.resolve("test.process", ticket: ticket, phase: .ready)
            monitor.opened("test.process", ticket: ticket, app: NSRunningApplication(processIdentifier: pid), error: nil)
            XCTAssertEqual(monitor.statuses["test.process"]?.phase, .ready)
        }
        monitor.stop()
        XCTAssertTrue(monitor.statuses.isEmpty)
    }
    @MainActor func testMissingProcessOrWorkspaceErrorCannotReportStartupSuccess() throws {
        let monitor = AppLaunchMonitor(); defer { monitor.stop() }
        let first = try XCTUnwrap(monitor.begin("app"))
        monitor.opened("app", ticket: first, app: nil, error: nil)
        XCTAssertEqual(monitor.statuses["app"]?.phase, .failed)
        let retry = try XCTUnwrap(monitor.begin("app"))
        monitor.opened("app", ticket: retry, app: nil, error: NSError(domain: "Launch", code: 42, userInfo: [NSLocalizedDescriptionKey: "Executable missing"]))
        XCTAssertTrue(monitor.statuses["app"]!.message(english: true).contains("Executable missing"))
    }
    @MainActor func testRequestSlowTimeoutAndLateSuccessRemainDistinct() throws {
        let monitor = AppLaunchMonitor(); defer { monitor.stop() }
        let ticket = try XCTUnwrap(monitor.begin("app"))
        XCTAssertEqual(monitor.statuses["app"]?.phase, .requesting)
        XCTAssertNil(monitor.begin("app"))
        monitor.elapsed("app", ticket: ticket, seconds: 8)
        XCTAssertEqual(monitor.statuses["app"]?.phase, .slowRequest)
        monitor.resolve("app", ticket: ticket, phase: .initializing)
        XCTAssertEqual(monitor.statuses["app"]?.phase, .slowInitialization)
        monitor.elapsed("app", ticket: ticket, seconds: 30)
        XCTAssertEqual(monitor.statuses["app"]?.phase, .unconfirmed)
        XCTAssertFalse(monitor.statuses["app"]?.pending ?? true)
        XCTAssertNil(monitor.begin("app"))
        monitor.resolve("app", ticket: ticket, phase: .ready)
        XCTAssertEqual(monitor.statuses["app"]?.phase, .ready)
    }
    @MainActor func testRetryIgnoresOldCallbacksAndFailureContainsReason() throws {
        let monitor = AppLaunchMonitor(); defer { monitor.stop() }
        let old = try XCTUnwrap(monitor.begin("app"))
        monitor.resolve("app", ticket: old, phase: .failed, detail: "Missing executable")
        XCTAssertTrue(monitor.statuses["app"]!.message(english: false).contains("Missing executable"))
        let new = try XCTUnwrap(monitor.begin("app"))
        monitor.resolve("app", ticket: old, phase: .ready)
        monitor.elapsed("app", ticket: old, seconds: 30)
        XCTAssertEqual(monitor.statuses["app"]?.phase, .requesting)
        monitor.resolve("app", ticket: new, phase: .ready)
        monitor.elapsed("app", ticket: new, seconds: 30)
        XCTAssertEqual(monitor.statuses["app"]?.phase, .ready)
    }
    @MainActor func testIndependentAppsAndCleanup() throws {
        let monitor = AppLaunchMonitor()
        let one = try XCTUnwrap(monitor.begin("one"))
        let two = try XCTUnwrap(monitor.begin("two"))
        monitor.resolve("one", ticket: one, phase: .initializing)
        monitor.resolve("two", ticket: two, phase: .failed, detail: "Denied")
        XCTAssertEqual(monitor.statuses["one"]?.phase, .initializing)
        XCTAssertEqual(monitor.statuses["two"]?.phase, .failed)
        monitor.stop()
        monitor.resolve("one", ticket: one, phase: .ready)
        XCTAssertTrue(monitor.statuses.isEmpty)
    }
}
