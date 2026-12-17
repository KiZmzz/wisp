import XCTest
@testable import HubCore

final class FinderArchiveRequestTests: XCTestCase {
    func testOnlyAuthenticatedContextMenuRequestsMayStartExtraction() {
        let accepted = URL(string: "desktophub://files?action=extract-here&path=%2Ftmp%2Fsample.zip&token=test-capability")!
        XCTAssertEqual(FinderArchiveRequest.decode(accepted, token: "test-capability")?.source.path, "/tmp/sample.zip")
        XCTAssertNil(FinderArchiveRequest.decode(accepted, token: "different-process"))
        for query in ["action=extract-here&path=%2Ftmp%2Fa.zip", "action=extract-here&path=relative.zip&token=test-capability", "action=extract-here&path=%2Ftmp%2Fa.zip&path=%2Ftmp%2Fb.zip&token=test-capability", "action=delete&path=%2Ftmp%2Fa.zip&token=test-capability"] {
            XCTAssertNil(FinderArchiveRequest.decode(URL(string: "desktophub://files?" + query)!, token: "test-capability"))
        }
    }
    func testChooseDestinationIsDistinctFromImmediateExtraction() {
        let request = FinderArchiveRequest.decode(URL(string: "desktophub://files?action=extract-to&path=%2Ftmp%2Fsample.zip&token=test-capability")!, token: "test-capability")
        XCTAssertEqual(request?.action, .chooseDestination)
    }
}
