import XCTest
@testable import DesktopHub

@MainActor private final class FocusHistoryResults {
    var values: [String] = []
}

final class FocusedWindowReaderTests: XCTestCase {
    func testUnresponsiveApplicationDoesNotBlockMainThreadAndHistoryRemainsOrdered() async {
        let gate = DispatchSemaphore(value: 0)
        let finished = expectation(description: "Serial focus history delivered")
        finished.expectedFulfillmentCount = 2
        let reader = FocusedWindowReader { pid in
            XCTAssertFalse(Thread.isMainThread)
            if pid == 1 { XCTAssertEqual(gate.wait(timeout: .now() + 3), .success) }
            return "\(pid):window"
        }
        let received = await MainActor.run { FocusHistoryResults() }
        await MainActor.run {
            for pid: Int32 in [1, 2] {
                reader.read(pid) { id in
                    XCTAssertTrue(Thread.isMainThread)
                    received.values.append(id ?? ""); finished.fulfill()
                }
            }
            // This must execute while the first app is still blocked in its AX query.
            gate.signal()
        }
        await fulfillment(of: [finished], timeout: 4)
        await MainActor.run { XCTAssertEqual(received.values, ["1:window", "2:window"]) }
    }
}
