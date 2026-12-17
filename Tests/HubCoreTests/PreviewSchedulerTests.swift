import XCTest
@testable import HubCore

final class PreviewSchedulerTests: XCTestCase {
    private actor Recorder {
        private(set) var started: [String] = []
        func record(_ key: String) { started.append(key) }
        func snapshot() -> [String] { started }
    }

    private func gate() -> (AsyncStream<Void>, AsyncStream<Void>.Continuation) {
        var continuation: AsyncStream<Void>.Continuation!
        let stream = AsyncStream<Void> { continuation = $0 }
        return (stream, continuation)
    }

    func testSelectedRunsBeforeEarlierVisibleRequests() async {
        let recorder = Recorder()
        let scheduler = PreviewScheduler(limit: 1)
        let (stream, release) = gate()
        let blocker = Task {
            await scheduler.run(key: "blocker", priority: .selected, session: 1) {
                for await _ in stream { break }
                return "blocker"
            }
        }
        // Let the blocker take the only slot before anything else is queued.
        try? await Task.sleep(for: .milliseconds(60))
        let background = Task {
            await scheduler.run(key: "background", priority: .background, session: 1) {
                await recorder.record("background"); return "b"
            }
        }
        let visible = Task {
            await scheduler.run(key: "visible", priority: .visible, session: 1) {
                await recorder.record("visible"); return "v"
            }
        }
        let selected = Task {
            await scheduler.run(key: "selected", priority: .selected, session: 1) {
                await recorder.record("selected"); return "s"
            }
        }
        try? await Task.sleep(for: .milliseconds(40))
        release.yield()
        _ = await (blocker.value, background.value, visible.value, selected.value)
        let order = await recorder.snapshot()
        XCTAssertEqual(order, ["selected", "visible", "background"])
    }

    func testDuplicateKeyDoesNotStartASecondCaptureAndOnlyPromotes() async {
        let recorder = Recorder()
        let scheduler = PreviewScheduler(limit: 1)
        let (stream, release) = gate()
        let first = Task {
            await scheduler.run(key: "blocker", priority: .selected, session: 1) {
                for await _ in stream { break }
                return "x"
            }
        }
        try? await Task.sleep(for: .milliseconds(60))
        let visible = Task {
            await scheduler.run(key: "w", priority: .visible, session: 1) {
                await recorder.record("w"); return "first"
            }
        }
        try? await Task.sleep(for: .milliseconds(30))
        let duplicate = await scheduler.run(key: "w", priority: .selected, session: 1) {
            await recorder.record("duplicate"); return "second"
        }
        XCTAssertNil(duplicate)
        release.yield()
        _ = await (first.value, visible.value)
        let started = await recorder.snapshot()
        XCTAssertEqual(started, ["w"])
    }

    func testCancellingAQueuedRequestFreesItsSlotImmediately() async {
        let recorder = Recorder()
        let scheduler = PreviewScheduler(limit: 1)
        let (stream, release) = gate()
        let blocker = Task {
            await scheduler.run(key: "blocker", priority: .selected, session: 1) {
                for await _ in stream { break }
                return "x"
            }
        }
        try? await Task.sleep(for: .milliseconds(60))
        let cancelled = Task {
            await scheduler.run(key: "cancelled", priority: .selected, session: 1) {
                await recorder.record("cancelled"); return "c"
            }
        }
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(scheduler.queuedCount, 1)
        cancelled.cancel()
        let value = await cancelled.value
        XCTAssertNil(value)
        XCTAssertEqual(scheduler.queuedCount, 0)
        release.yield()
        _ = await blocker.value
        let started = await recorder.snapshot()
        XCTAssertEqual(started, [])
    }

    func testSessionCancellationLeavesOtherSessionsAlone() async {
        let recorder = Recorder()
        let scheduler = PreviewScheduler(limit: 1)
        let (stream, release) = gate()
        let blocker = Task {
            await scheduler.run(key: "blocker", priority: .selected, session: 0) {
                for await _ in stream { break }
                return "x"
            }
        }
        try? await Task.sleep(for: .milliseconds(60))
        let launchpad = Task {
            await scheduler.run(key: "launchpad", priority: .visible, session: 0) {
                await recorder.record("launchpad"); return "l"
            }
        }
        let switcher = Task {
            await scheduler.run(key: "switcher", priority: .selected, session: 7) {
                await recorder.record("switcher"); return "s"
            }
        }
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(scheduler.queuedCount, 2)
        scheduler.cancel(session: 7)
        let dropped = await switcher.value
        XCTAssertNil(dropped)
        XCTAssertEqual(scheduler.queuedCount, 1)
        release.yield()
        _ = await (blocker.value, launchpad.value)
        let started = await recorder.snapshot()
        XCTAssertEqual(started, ["launchpad"])
    }

    func testCancelAllReleasesQueuedCallers() async {
        let scheduler = PreviewScheduler(limit: 1)
        let (stream, release) = gate()
        let blocker = Task {
            await scheduler.run(key: "blocker", priority: .selected, session: 0) {
                for await _ in stream { break }
                return "x"
            }
        }
        try? await Task.sleep(for: .milliseconds(60))
        let queued = Task {
            await scheduler.run(key: "queued", priority: .visible, session: 0) { "q" }
        }
        try? await Task.sleep(for: .milliseconds(30))
        scheduler.cancelAll()
        let value = await queued.value
        XCTAssertNil(value)
        release.yield()
        _ = await (blocker.value)
        XCTAssertEqual(scheduler.queuedCount, 0)
        XCTAssertEqual(scheduler.runningCount, 0)
    }
}
