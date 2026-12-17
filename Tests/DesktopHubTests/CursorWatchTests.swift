import XCTest
import AppKit
@testable import DesktopHub

final class CursorWatchTests: XCTestCase {
    @MainActor func testFingerprintIncludesPixelsNotJustSizeAndHotspot() throws {
        let black = try cursor(fill: 0)
        let white = try cursor(fill: 255)
        XCTAssertEqual(black.image.size, white.image.size)
        XCTAssertEqual(black.hotSpot, white.hotSpot)
        let blackPrint = CursorWatch.fingerprint(black)
        let whitePrint = CursorWatch.fingerprint(white)
        XCTAssertTrue(blackPrint.contains("content="))
        XCTAssertFalse(blackPrint.contains("content=unavailable"))
        XCTAssertNotEqual(blackPrint, whitePrint)
    }

    @MainActor func testSystemCursorsExposeContentDigests() {
        _ = NSApplication.shared
        let arrow = CursorWatch.fingerprint(.arrow)
        let resize = CursorWatch.fingerprint(.resizeUpDown)
        XCTAssertTrue(arrow.contains("content="))
        XCTAssertFalse(arrow.contains("content=unavailable"))
        XCTAssertFalse(resize.contains("content=unavailable"))
        XCTAssertNotEqual(arrow, resize)
    }

    @MainActor private func cursor(fill: UInt8) throws -> NSCursor {
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 28, pixelsHigh: 40,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let bytes = try XCTUnwrap(rep.bitmapData)
        memset(bytes, Int32(fill), rep.bytesPerRow * rep.pixelsHigh)
        let image = NSImage(size: NSSize(width: 28, height: 40))
        image.addRepresentation(rep)
        return NSCursor(image: image, hotSpot: NSPoint(x: 5, y: 5))
    }
}
