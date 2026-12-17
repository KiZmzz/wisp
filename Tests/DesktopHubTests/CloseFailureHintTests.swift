import XCTest
import ApplicationServices
@testable import DesktopHub

final class CloseFailureHintTests: XCTestCase {
    func testRefusedCloseIsNamedAndDistinctFromAnUnreadableWindow() {
        let refused = HubCoordinator.closeFailureHint(.actionUnsupported, app: "Preview", title: "Report.pdf", english: false)
        let notResponding = HubCoordinator.closeFailureHint(.cannotComplete, app: "Preview", title: "Report.pdf", english: false)
        XCTAssertNotEqual(refused, notResponding)
        for text in [refused, notResponding] {
            XCTAssertTrue(text.contains("Preview"), text)
            XCTAssertTrue(text.contains("Report.pdf"), text)
        }
        XCTAssertTrue(refused.contains("不支持"), refused)
        XCTAssertTrue(notResponding.contains("没有响应"), notResponding)
    }

    func testEnglishMessageKeepsBothNames() {
        let text = HubCoordinator.closeFailureHint(.actionUnsupported, app: "Preview", title: "Report.pdf", english: true)
        XCTAssertTrue(text.contains("Preview"), text)
        XCTAssertTrue(text.contains("Report.pdf"), text)
        XCTAssertTrue(text.contains("does not support"), text)
    }

    func testGoneWindowAndUnknownErrorsStillNameTheWindow() {
        let gone = HubCoordinator.closeFailureHint(.invalidUIElement, app: "Preview", title: "Report.pdf", english: false)
        XCTAssertTrue(gone.contains("Report.pdf"), gone)
        let other = HubCoordinator.closeFailureHint(.invalidUIElement, app: "Preview", title: "Report.pdf", english: true)
        XCTAssertTrue(other.contains("Report.pdf"), other)
    }
}
