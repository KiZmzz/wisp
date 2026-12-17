import XCTest
import ApplicationServices
@testable import DesktopHub

final class WindowFocusWorkerTests: XCTestCase {
    func testNativeRecoveryAllowsAlreadyFrontmostTargetButNeverSupersededRequest() {
        XCTAssertTrue(WindowActivationRecovery.mayReopen(current: true, front: 10, target: 10, previousFront: 20, ownPID: 30))
        for front: pid_t? in [nil, 10, 20, 30] {
            XCTAssertTrue(WindowActivationRecovery.mayReopen(current: true, front: front, target: 10, previousFront: 20, ownPID: 30))
            XCTAssertFalse(WindowActivationRecovery.mayReopen(current: false, front: front, target: 10, previousFront: 20, ownPID: 30))
        }
        XCTAssertFalse(WindowActivationRecovery.mayReopen(current: true, front: 40, target: 10, previousFront: 20, ownPID: 30))
    }

    func testOnlyDisabledAPIRechecksAccessRatherThanMislabelingEveryFailure() {
        XCTAssertEqual(WindowFocusRecovery.forResult(.success), .none)
        XCTAssertEqual(WindowFocusRecovery.forResult(.apiDisabled), .recheckAccess)
        XCTAssertEqual(WindowFocusRecovery.forResult(.invalidUIElement), .refreshWindows)
        for error in [AXError.cannotComplete, .actionUnsupported, .attributeUnsupported, .failure, .illegalArgument, .notImplemented] {
            XCTAssertEqual(WindowFocusRecovery.forResult(error), .nativeActivation)
        }
    }
    func testBlockedAXDoesNotDelayNativeActivationAndStaleErrorIsDiscarded() async {
        let started = expectation(description: "AX operation started")
        let finished = expectation(description: "Latest focus completed")
        let release = DispatchSemaphore(value: 0)
        let worker = WindowFocusWorker()
        await MainActor.run {
            var activated = false
            worker.submit(activate: { activated = true }, operation: {
                XCTAssertFalse(Thread.isMainThread)
                started.fulfill()
                XCTAssertEqual(release.wait(timeout: .now() + 4), .success)
                return .apiDisabled
            }, completion: { _ in XCTFail("Superseded permission error must not be delivered") })
            XCTAssertTrue(activated)
        }
        await fulfillment(of: [started], timeout: 3)
        await MainActor.run {
            var activated = false
            worker.submit(activate: { activated = true }, operation: {
                XCTAssertFalse(Thread.isMainThread); return .success
            }, completion: { result in
                XCTAssertTrue(Thread.isMainThread)
                XCTAssertEqual(result, .success); finished.fulfill()
            })
            // The old AX request is still blocked here.
            XCTAssertTrue(activated)
            release.signal()
        }
        await fulfillment(of: [finished], timeout: 3)
    }
    func testCancelDiscardsOutstandingCompletion() async {
        let started = expectation(description: "AX started")
        let operationDone = expectation(description: "AX returned")
        let release = DispatchSemaphore(value: 0)
        let worker = WindowFocusWorker()
        await MainActor.run {
            worker.submit(activate: {}, operation: {
                started.fulfill()
                XCTAssertEqual(release.wait(timeout: .now() + 4), .success)
                operationDone.fulfill(); return .invalidUIElement
            }, completion: { _ in XCTFail("Cancelled focus must not publish a result") })
        }
        await fulfillment(of: [started], timeout: 3)
        await MainActor.run { worker.cancel(); release.signal() }
        await fulfillment(of: [operationDone], timeout: 3)
        // Drain callbacks already posted from the serial worker.
        await MainActor.run {}
    }
}
