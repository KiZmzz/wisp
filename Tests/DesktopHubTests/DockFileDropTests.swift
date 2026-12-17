import XCTest
import UniformTypeIdentifiers
@testable import DesktopHub

final class DockFileDropTests: XCTestCase {
    func testConcurrentFileLoadingPreservesDraggedOrder() async {
        let delivered = expectation(description: "Ordered URLs delivered")
        let urls = [URL(fileURLWithPath: "/tmp/first.txt"), URL(fileURLWithPath: "/tmp/第二个.txt")]
        await MainActor.run {
            let providers = urls.enumerated().map { index, url in
                let provider = NSItemProvider()
                provider.registerDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier, visibility: .all) { completion in
                    DispatchQueue.global().asyncAfter(deadline: .now() + (index == 0 ? 0.08 : 0)) {
                        completion(url.dataRepresentation, nil)
                    }
                    return nil
                }
                return provider
            }
            XCTAssertTrue(FileDrop.urls(from: providers) { loaded in
                XCTAssertTrue(Thread.isMainThread)
                XCTAssertEqual(loaded, urls)
                delivered.fulfill()
            })
        }
        await fulfillment(of: [delivered], timeout: 3)
    }
}
