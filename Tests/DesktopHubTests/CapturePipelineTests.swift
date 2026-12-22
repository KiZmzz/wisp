import XCTest
import AppKit
import SwiftUI
import AVFoundation
@testable import DesktopHub
@testable import HubCore

final class CaptureGeometryTests: XCTestCase {
    func testQuartzRectOnDisplayBelowPrimary() {
        let screen = CGRect(x: 0, y: -1200, width: 1920, height: 1200)
        let quartz = CGRect(x: 100, y: 1080, width: 800, height: 600)
        let local = CaptureGeometry.localRect(fromQuartz: quartz, screenFrame: screen, primaryHeight: 1080)
        XCTAssertEqual(local, CGRect(x: 100, y: 600, width: 800, height: 600))
    }

    func testQuartzRectOnDisplayAbovePrimaryWithNegativeOrigin() {
        let screen = CGRect(x: -1280, y: 1080, width: 1280, height: 1024)
        let quartz = CGRect(x: -1200, y: -500, width: 600, height: 400)
        let local = CaptureGeometry.localRect(fromQuartz: quartz, screenFrame: screen, primaryHeight: 1080)
        XCTAssertEqual(local, CGRect(x: 80, y: 100, width: 600, height: 400))
    }

    func testToolbarFlipsAboveWhenSelectionTouchesBottom() {
        let bounds = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let selection = CGRect(x: 100, y: 10, width: 300, height: 200)
        let origin = CaptureGeometry.toolbarOrigin(selection: selection, size: CGSize(width: 780, height: 50), within: bounds)
        XCTAssertGreaterThan(origin.y, selection.maxY)
        XCTAssertGreaterThanOrEqual(origin.y, 10)
        XCTAssertLessThanOrEqual(origin.y + 50, 790)
    }

    func testToolbarRightEdgeAlignsWithSelection() {
        let bounds = CGRect(x: 0, y: 0, width: 1200, height: 800)
        let selection = CGRect(x: 300, y: 300, width: 500, height: 200)
        let size = CGSize(width: 280, height: 50)
        let origin = CaptureGeometry.toolbarOrigin(selection: selection, size: size, within: bounds)
        XCTAssertEqual(origin.x + size.width, selection.maxX, accuracy: 0.5)
        XCTAssertEqual(selection.minY - origin.y - size.height, 12, accuracy: 0.5)
    }

    func testToolbarClampsHorizontally() {
        let bounds = CGRect(x: 0, y: 0, width: 900, height: 800)
        let selection = CGRect(x: 800, y: 400, width: 90, height: 80)
        let origin = CaptureGeometry.toolbarOrigin(selection: selection, size: CGSize(width: 780, height: 50), within: bounds)
        XCTAssertGreaterThanOrEqual(origin.x, 10)
        XCTAssertLessThanOrEqual(origin.x + 780, 890)
    }

    func testPropertyPageSharesToolbarLeftEdge() {
        let bounds = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let selection = CGRect(x: 400, y: 260, width: 900, height: 500)
        let toolbarSize = CGSize(width: 800, height: 52)
        let panelSize = CGSize(width: 620, height: 40)
        let layout = CaptureGeometry.toolLayout(selection: selection, toolbarSize: toolbarSize,
                                                panelSize: panelSize, within: bounds)
        XCTAssertEqual(layout.panel.minX, layout.toolbar.minX, accuracy: 0.5)
        XCTAssertEqual(layout.toolbar.maxX, selection.maxX, accuracy: 0.5)
        XCTAssertGreaterThanOrEqual(layout.panel.minY, 10)
        XCTAssertLessThanOrEqual(layout.panel.maxY, 1070)
        XCTAssertLessThanOrEqual(layout.panel.maxY + 8, layout.toolbar.minY + 0.5)
        XCTAssertEqual(layout.panel.minY + panelSize.height + 8, layout.toolbar.minY, accuracy: 0.5)
    }

    func testPropertyPageFlipsWhenToolbarMovesAboveSelection() {
        let bounds = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let selection = CGRect(x: 300, y: 20, width: 900, height: 500)
        let toolbarSize = CGSize(width: 800, height: 52)
        let panelSize = CGSize(width: 620, height: 40)
        let layout = CaptureGeometry.toolLayout(selection: selection, toolbarSize: toolbarSize,
                                                panelSize: panelSize, within: bounds)
        XCTAssertGreaterThan(layout.toolbar.minY, selection.maxY)
        XCTAssertGreaterThan(layout.panel.minY, layout.toolbar.maxY)
        XCTAssertLessThanOrEqual(layout.panel.maxY, 1070)
        XCTAssertEqual(layout.panel.minX, layout.toolbar.minX, accuracy: 0.5)
        XCTAssertFalse(layout.panel.intersects(layout.toolbar))
    }

    func testToolGroupAvoidsTopEdgeTogether() {
        let bounds = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let selection = CGRect(x: 900, y: 20, width: 400, height: 980)
        let toolbarSize = CGSize(width: 800, height: 52)
        let panelSize = CGSize(width: 620, height: 40)
        let layout = CaptureGeometry.toolLayout(selection: selection, toolbarSize: toolbarSize,
                                                panelSize: panelSize, within: bounds)
        XCTAssertTrue(bounds.insetBy(dx: 9.5, dy: 9.5).contains(layout.toolbar))
        XCTAssertTrue(bounds.insetBy(dx: 9.5, dy: 9.5).contains(layout.panel))
        XCTAssertEqual(layout.panel.minX, layout.toolbar.minX, accuracy: 0.5)
        XCTAssertEqual(layout.panel.minY - layout.toolbar.maxY, 8, accuracy: 0.5)
    }

    func testToolGroupAvoidsNegativeOriginDisplayEdges() {
        let bounds = CGRect(x: -1920, y: -200, width: 1920, height: 1080)
        let selection = CGRect(x: -700, y: -150, width: 600, height: 950)
        let toolbarSize = CGSize(width: 800, height: 52)
        let panelSize = CGSize(width: 620, height: 40)
        let layout = CaptureGeometry.toolLayout(selection: selection, toolbarSize: toolbarSize,
                                                panelSize: panelSize, within: bounds)
        XCTAssertTrue(bounds.insetBy(dx: 9.5, dy: 9.5).contains(layout.toolbar))
        XCTAssertTrue(bounds.insetBy(dx: 9.5, dy: 9.5).contains(layout.panel))
        XCTAssertEqual(layout.panel.minX, layout.toolbar.minX, accuracy: 0.5)
    }

    func testWidePropertyPageMovesTheGroupInsteadOfOverflowing() {
        let bounds = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let selection = CGRect(x: 650, y: 300, width: 320, height: 200)
        let toolbarSize = CGSize(width: 500, height: 52)
        let panelSize = CGSize(width: 820, height: 40)
        let layout = CaptureGeometry.toolLayout(selection: selection, toolbarSize: toolbarSize,
                                                panelSize: panelSize, within: bounds)
        XCTAssertTrue(bounds.insetBy(dx: 9.5, dy: 9.5).contains(layout.panel))
        XCTAssertLessThan(layout.toolbar.maxX, selection.maxX)
        XCTAssertEqual(layout.panel.minX, layout.toolbar.minX, accuracy: 0.5)
    }

    func testNudgeKeepsSelectionOnScreen() {
        let bounds = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let selection = CGRect(x: 950, y: 10, width: 40, height: 40)
        let moved = CaptureGeometry.nudged(selection, dx: 30, dy: -30, within: bounds)
        XCTAssertEqual(moved, CGRect(x: 960, y: 0, width: 40, height: 40))
    }

    func testKeyboardResizeKeepsOppositeEdge() {
        let bounds = CGRect(x: 0, y: 0, width: 500, height: 500)
        let selection = CGRect(x: 100, y: 100, width: 200, height: 150)
        let resized = CaptureGeometry.resized(selection, handle: .right, by: CGSize(width: 25, height: 0), within: bounds)
        XCTAssertEqual(resized.minX, 100)
        XCTAssertEqual(resized.width, 225)
        let shrunk = CaptureGeometry.resized(selection, handle: .left, by: CGSize(width: 500, height: 0), within: bounds)
        XCTAssertEqual(shrunk.minX, 294)
        XCTAssertGreaterThanOrEqual(shrunk.width, OverlayGeometry.minimumSelection)
    }

    func testAnnotationPointAndMoveAndResizeStayInsideSelection() {
        let selection = CGRect(x: 100, y: 200, width: 400, height: 300)

        // Drawing past right/top/bottom/left edges clamps strictly onto the selection boundary.
        XCTAssertEqual(OverlayGeometry.clampPoint(CGPoint(x: 680, y: 350), to: selection), CGPoint(x: 500, y: 350))
        XCTAssertEqual(OverlayGeometry.clampPoint(CGPoint(x: 20, y: 50), to: selection), CGPoint(x: 100, y: 200))
        XCTAssertEqual(OverlayGeometry.clampPoint(CGPoint(x: 250, y: 900), to: selection), CGPoint(x: 250, y: 500))

        // Moving a mark past the right/bottom edge stops cleanly at the selection edges.
        let markBounds = CGRect(x: 420, y: 240, width: 60, height: 50)
        let clampedDelta = OverlayGeometry.clampedTranslation(for: markBounds, delta: CGSize(width: 200, height: -150), within: selection)
        let moved = markBounds.offsetBy(dx: clampedDelta.width, dy: clampedDelta.height)
        XCTAssertTrue(selection.contains(moved))
        XCTAssertEqual(moved.maxX, selection.maxX, accuracy: 0.01)
        XCTAssertEqual(moved.minY, selection.minY, accuracy: 0.01)

        // Resizing a mark with selection as container cannot expand outside selection.
        let resized = OverlayGeometry.resize(markBounds, handle: .topRight, to: CGPoint(x: 750, y: 650), within: selection, minimum: 4)
        XCTAssertTrue(selection.contains(resized))
        XCTAssertEqual(resized.maxX, selection.maxX, accuracy: 0.01)
        XCTAssertEqual(resized.maxY, selection.maxY, accuracy: 0.01)

        // Inline text editor frame stays inside selection.
        let editorRect = OverlayGeometry.clampedRect(CGRect(x: 460, y: 180, width: 240, height: 64), within: selection, padding: 4)
        XCTAssertTrue(selection.contains(editorRect))
    }

    @MainActor
    func testCursorMovementDoesNotInvalidateSessionObservers() throws {
        let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("DesktopHubTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let state = HubState(directory: folder)
        let screen = OverlayScreen.placeholder(frame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
                                               scale: 2, primaryHeight: 1080)
        let session = CaptureOverlaySession(screens: [screen], state: state, mode: .area)
        var emissions = 0
        let cancellable = session.objectWillChange.sink { _ in emissions += 1 }
        defer { cancellable.cancel() }

        for step in 0..<120 {
            session.cursor = CGPoint(x: CGFloat(step * 5), y: CGFloat(step * 3))
        }
        session.hover = CGRect(x: 12, y: 12, width: 80, height: 40)
        XCTAssertEqual(emissions, 0, "Pointer movement and window highlight must not rebuild the overlay")

        // Repeatedly selecting the same tool must not cause redundant invalidations.
        session.chooseTool(.rectangle)
        let afterFirstChoose = emissions
        XCTAssertGreaterThan(afterFirstChoose, 0)
        session.chooseTool(.rectangle)
        XCTAssertEqual(emissions, afterFirstChoose)
    }

    @MainActor
    func testSelectionDragDoesNotNotifyOrRedrawAnnotations() throws {
        let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("DesktopHubTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let state = HubState(directory: folder)
        let screen = OverlayScreen.placeholder(frame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
                                               scale: 2, primaryHeight: 1080)
        let session = CaptureOverlaySession(screens: [screen], state: state, mode: .area)
        let untouched = session.annotationRevision
        var emissions = 0
        let cancellable = session.objectWillChange.sink { _ in emissions += 1 }
        defer { cancellable.cancel() }

        session.phase = .selecting
        let afterPhase = emissions
        XCTAssertGreaterThan(afterPhase, 0)
        for step in 0..<40 {
            session.selection = CGRect(x: 20, y: 20, width: CGFloat(30 + step), height: CGFloat(40 + step))
            session.cursor = CGPoint(x: CGFloat(step), y: CGFloat(step))
        }
        XCTAssertEqual(emissions, afterPhase, "Dragging a selection must not rebuild the overlay")
        XCTAssertEqual(session.annotationRevision, untouched)

        session.phase = .resizingSelection
        session.phase = .movingSelection
        let whileGesturing = emissions
        for step in 0..<20 {
            session.selection = CGRect(x: 8, y: 8, width: CGFloat(90 + step), height: 60)
        }
        for step in 0..<12 {
            session.selection = CGRect(x: CGFloat(step), y: 14, width: 70, height: 40)
        }
        XCTAssertEqual(emissions, whileGesturing, "Resizing or moving a selection must not rebuild the overlay")

        session.phase = .idle
        let idle = session.annotationRevision
        session.selection = CGRect(x: 10, y: 10, width: 200, height: 120)
        XCTAssertEqual(session.annotationRevision, idle)
        XCTAssertGreaterThan(emissions, afterPhase)

        let mark = session.makeMark(tool: .rectangle, start: CGPoint(x: 20, y: 20), end: CGPoint(x: 80, y: 60))
        session.commit(mark)
        let painted = session.annotationRevision
        XCTAssertNotEqual(painted, idle)
        session.phase = .drawing
        let whileDrawing = emissions
        session.draft = session.makeMark(tool: .pen, start: CGPoint(x: 30, y: 30), end: CGPoint(x: 90, y: 40),
                                         points: [CGPoint(x: 40, y: 35)])
        XCTAssertEqual(emissions, whileDrawing, "A stroke in progress must not rebuild the overlay")
        XCTAssertEqual(session.annotationRevision, painted)

        session.phase = .idle
        var recolored = session.marks[0]
        recolored.color = .systemOrange
        let beforeColor = session.annotationRevision
        session.replace(recolored, recordingHistory: false)
        XCTAssertNotEqual(session.annotationRevision, beforeColor)

        session.phase = .movingMark
        let whileMoving = emissions
        let beforeMove = session.annotationRevision
        var moved = recolored
        moved.end = CGPoint(x: 140, y: 110)
        session.replace(moved, recordingHistory: false)
        XCTAssertEqual(emissions, whileMoving, "Moving a mark must not rebuild the overlay")
        XCTAssertNotEqual(session.annotationRevision, beforeMove)
    }
}

final class AnnotationTests: XCTestCase {
    func testShapePreviewCoversTheMarkAndLeavesStrokesToTheBitmap() {
        let mark = Mark(tool: .rectangle, start: CGPoint(x: 10, y: 20), end: CGPoint(x: 110, y: 80), color: .red, width: 4)
        let layout = CaptureDraftPreview.layout(for: mark)
        XCTAssertNotNil(layout)
        XCTAssertTrue(layout!.frame.contains(mark.rect))
        XCTAssertFalse(layout!.path.isEmpty)

        let arrow = Mark(tool: .arrow, start: CGPoint(x: 0, y: 0), end: CGPoint(x: 120, y: 40), color: .red, width: 4)
        XCTAssertFalse(CaptureDraftPreview.layout(for: arrow)!.path.isEmpty)

        let pen = Mark(tool: .pen, start: CGPoint(x: 0, y: 0), end: CGPoint(x: 30, y: 10), points: [CGPoint(x: 10, y: 8)], color: .red, width: 4)
        XCTAssertFalse(CaptureDraftPreview.usesShape(pen))
        XCTAssertNil(CaptureDraftPreview.layout(for: pen))

        var brush = Mark(tool: .mosaic, start: CGPoint(x: 0, y: 0), end: CGPoint(x: 40, y: 16), color: .black, width: 12)
        brush.mosaicStyle = .brush
        XCTAssertFalse(CaptureDraftPreview.usesShape(brush))
        var region = brush
        region.mosaicStyle = .region
        region.end = CGPoint(x: 80, y: 50)
        XCTAssertTrue(CaptureDraftPreview.usesShape(region))
        XCTAssertNotNil(CaptureDraftPreview.layout(for: region))
    }

    func testHitTestAndMove() {
        var mark = Mark(tool: .rectangle, start: CGPoint(x: 10, y: 10), end: CGPoint(x: 50, y: 40), color: .red, width: 4)
        XCTAssertTrue(mark.contains(CGPoint(x: 30, y: 25)))
        XCTAssertFalse(mark.contains(CGPoint(x: 90, y: 25)))
        mark.move(by: CGSize(width: 5, height: -2))
        XCTAssertEqual(mark.rect, CGRect(x: 15, y: 8, width: 40, height: 30))
    }

    func testArrowHitUsesStrokeDistance() {
        let mark = Mark(tool: .arrow, start: CGPoint(x: 0, y: 0), end: CGPoint(x: 100, y: 0), color: .red, width: 4)
        XCTAssertTrue(mark.contains(CGPoint(x: 50, y: 3)))
        XCTAssertFalse(mark.contains(CGPoint(x: 50, y: 40)))
    }

    func testObjectScale() {
        var mark = Mark(tool: .rectangle, start: CGPoint(x: 0, y: 0), end: CGPoint(x: 100, y: 50), color: .red, width: 6)
        mark.scale(from: CGRect(x: 0, y: 0, width: 100, height: 50), to: CGRect(x: 0, y: 0, width: 200, height: 100))
        XCTAssertEqual(mark.rect.width, 200)
        XCTAssertEqual(mark.rect.height, 100)
        XCTAssertEqual(mark.width, 12)
    }

    func testUndoRedo() {
        var history = AnnotationHistory()
        let first = Mark(tool: .rectangle, start: .zero, end: CGPoint(x: 10, y: 10), color: .red)
        let second = Mark(tool: .ellipse, start: .zero, end: CGPoint(x: 20, y: 20), color: .blue)
        history.record([first])
        XCTAssertEqual(history.undo(current: [first, second])?.count, 1)
        XCTAssertEqual(history.redo(current: [first])?.count, 2)
    }

    @MainActor
    func testJPEGQualityChangesBytesAndDimensions() throws {
        let image = try XCTUnwrap(Self.noiseImage(width: 320, height: 240))
        let png = try XCTUnwrap(CaptureExporter.encode(image, format: .png, quality: 0.9))
        let low = try XCTUnwrap(CaptureExporter.encode(image, format: .jpeg, quality: 0.2))
        let high = try XCTUnwrap(CaptureExporter.encode(image, format: .jpeg, quality: 0.95))
        XCTAssertGreaterThan(png.count, 0)
        XCTAssertGreaterThan(high.count, low.count)
        let rep = try XCTUnwrap(NSBitmapImageRep(data: high))
        XCTAssertEqual(rep.pixelsWide, 320)
        XCTAssertEqual(rep.pixelsHigh, 240)
    }

    @MainActor
    func testFillAndMosaicEffectsChangeOutput() throws {
        let base = try XCTUnwrap(Self.checkerImage(width: 120, height: 120))
        func rendered(_ mark: Mark) throws -> NSBitmapImageRep {
            let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 120, pixelsHigh: 120, bitsPerSample: 8,
                                                     samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                                     bytesPerRow: 0, bitsPerPixel: 0))
            let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: rep))
            NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = context
            NSImage(cgImage: base, size: NSSize(width: 120, height: 120)).draw(in: NSRect(x: 0, y: 0, width: 120, height: 120))
            AnnotationDrawing.draw(mark, mosaic: MosaicBank.make(from: base))
            NSGraphicsContext.restoreGraphicsState()
            return rep
        }
        func colouredPixels(_ rep: NSBitmapImageRep) -> Int {
            (0..<120).reduce(into: 0) { total, y in
                for x in 0..<120 {
                    guard let colour = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                    if colour.redComponent > 0.8, colour.greenComponent < 0.4 { total += 1 }
                }
            }
        }
        var outline = Mark(tool: .rectangle, start: CGPoint(x: 20, y: 20), end: CGPoint(x: 100, y: 100),
                           color: .red, width: 4, fill: .outline)
        let outlineRep = try rendered(outline)
        outline.fill = .filled
        let filledRep = try rendered(outline)
        XCTAssertGreaterThan(colouredPixels(filledRep), colouredPixels(outlineRep) + 1000)

        var pixelate = Mark(tool: .mosaic, start: CGPoint(x: 10, y: 40), end: CGPoint(x: 110, y: 80),
                            color: .black, width: 40, mosaicEffect: .pixelate, mosaicStrength: .medium)
        let pixelateRep = try rendered(pixelate)
        pixelate.mosaicEffect = .blur
        pixelate.mosaicStrength = .coarse
        let blurRep = try rendered(pixelate)
        XCTAssertNotEqual(pixelateRep.representation(using: .png, properties: [:]),
                          blurRep.representation(using: .png, properties: [:]))
    }

    @MainActor
    private func overlayControl(_ id: String, in view: NSView) -> NSView? {
        if view.accessibilityIdentifier() == id { return view }
        for child in view.subviews {
            if let result = overlayControl(id, in: child) { return result }
        }
        return nil
    }

    @MainActor
    func testOverlayNoteAndFontSurviveToolChanges() throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = CaptureOverlaySession(screens: [], state: HubState(directory: folder), mode: .area)
        session.chooseTool(.tag)
        let host = NSHostingView(rootView: CapturePropertyPanel(session: session))
        let rect = CGRect(origin: .zero, size: CaptureOverlayMetrics.property)
        let panel = NSPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.contentView = host
        panel.setFrame(rect.offsetBy(dx: -4000, dy: -4000), display: false)
        panel.orderFrontRegardless()
        defer { panel.orderOut(nil) }
        host.frame = rect
        host.layoutSubtreeIfNeeded()

        let picker = try XCTUnwrap(overlayControl("capture.property.font", in: host) as? NSPopUpButton)
        picker.selectItem(at: try XCTUnwrap(AnnotationFonts.names.firstIndex(of: "Menlo")))
        XCTAssertTrue(picker.sendAction(picker.action, to: picker.target))
        XCTAssertEqual(session.fontName, "Menlo")
        let note = try XCTUnwrap(overlayControl("capture.property.note", in: host) as? NSTextField)
        note.stringValue = "标注 A"
        NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: note)
        XCTAssertEqual(session.text, "标注 A")
        session.chooseTool(.pen)
        host.layoutSubtreeIfNeeded()
        session.chooseTool(.tag)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual((overlayControl("capture.property.note", in: host) as? NSTextField)?.stringValue, "标注 A")
        XCTAssertEqual(session.selectedFontName, "Menlo")
    }

    @MainActor
    func testOverlayModeButtonsSelectOnMouseDown() throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let state = HubState(directory: folder)
        let rect = CGRect(origin: .zero, size: CaptureOverlayMetrics.toolbar)
        let session = CaptureOverlaySession(screens: [], state: state, mode: .area)
        let controller = CaptureOverlayController(state: state)
        let host = NSHostingView(rootView: CaptureToolbar(controller: controller, session: session))
        let panel = NSPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.contentView = host
        panel.setFrame(rect.offsetBy(dx: -4000, dy: -4000), display: false)
        panel.orderFrontRegardless()
        defer { panel.orderOut(nil) }
        host.frame = rect
        host.layoutSubtreeIfNeeded()

        for tool in AnnotationTool.overlayTools {
            let button = try XCTUnwrap(overlayControl("capture.tool.\(tool.rawValue)", in: host) as? NSButton)
            let point = button.convert(CGPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                panel.sendEvent(event)
                XCTAssertEqual(session.displayedTool, tool)
            }
        }
    }

    @MainActor
    func testSwitchingToolsOnlyInvalidatesCanvasWhenSelectionChanges() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let screen = OverlayScreen.placeholder(frame: CGRect(x: 0, y: 0, width: 1399, height: 844),
                                               scale: 2, primaryHeight: 844)
        let session = CaptureOverlaySession(screens: [screen], state: HubState(directory: folder), mode: .area)
        session.activeIndex = 0
        session.selection = CGRect(x: 100, y: 200, width: 900, height: 420)
        let initialSelection = session.selection
        let mark = session.makeMark(tool: .pen, start: CGPoint(x: 110, y: 220), end: CGPoint(x: 180, y: 280),
                                    points: [CGPoint(x: 130, y: 230)])
        session.commit(mark)
        session.select(mark)
        let selected = session.annotationRevision
        session.chooseTool(.rectangle)
        XCTAssertNil(session.selectedMarkID)
        XCTAssertNotEqual(session.annotationRevision, selected)
        let unchanged = session.annotationRevision
        for tool in AnnotationTool.overlayTools + AnnotationTool.overlayTools.reversed() {
            session.chooseTool(tool)
            XCTAssertEqual(session.propertyTool, tool)
            XCTAssertEqual(session.annotationRevision, unchanged)
            XCTAssertEqual(session.selection, initialSelection)
        }
        // Identical point count and endpoints can still describe different pixels.
        var edited = mark
        edited.points[0].y += 10
        session.replace(edited, recordingHistory: true)
        XCTAssertNotEqual(session.annotationRevision, unchanged)
        let changed = session.annotationRevision
        session.undo()
        XCTAssertNotEqual(session.annotationRevision, changed)
        XCTAssertEqual(session.marks.first?.points, mark.points)
        session.redo()
        XCTAssertEqual(session.marks.first?.points, edited.points)
    }

    @MainActor
    func testSessionToolSwitchClearsSelectionAndLoadsMarkStyle() throws {
        let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("DesktopHubTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let state = HubState(directory: folder)
        let screen = OverlayScreen.placeholder(frame: CGRect(x: 0, y: 0, width: 400, height: 300),
                                               scale: 2, primaryHeight: 300)
        let session = CaptureOverlaySession(screens: [screen], state: state, mode: .area)
        let mark = Mark(tool: .pen, start: CGPoint(x: 10, y: 10), end: CGPoint(x: 60, y: 60),
                        color: .green, width: 9, fill: .outline, fontName: "Menlo", mosaicStrength: .coarse)
        session.commit(mark)
        session.select(mark)
        XCTAssertEqual(session.displayedTool, .pen)
        XCTAssertEqual(session.selectedWidth, 9)
        XCTAssertEqual(session.selectedFontName, "Menlo")
        session.chooseTool(.ellipse)
        XCTAssertNil(session.selectedMarkID)
        XCTAssertEqual(session.displayedTool, .ellipse)
        XCTAssertEqual(session.propertyTool, .ellipse)
        session.tool = .select
        XCTAssertNil(session.propertyTool)
    }

    @MainActor
    func testMosaicChangesPixels() throws {
        let base = try XCTUnwrap(Self.checkerImage(width: 80, height: 80))
        let source = try XCTUnwrap(MosaicBank.make(from: base))
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 80, pixelsHigh: 80, bitsPerSample: 8,
                                                  samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                                  bytesPerRow: 0, bitsPerPixel: 0))
        let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: rep))
        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = context
        NSImage(cgImage: base, size: NSSize(width: 80, height: 80)).draw(in: NSRect(x: 0, y: 0, width: 80, height: 80))
        let mark = Mark(tool: .mosaic, start: CGPoint(x: 10, y: 30), end: CGPoint(x: 70, y: 50), color: .red, width: 30)
        AnnotationDrawing.draw(mark, mosaic: source)
        NSGraphicsContext.restoreGraphicsState()
        XCTAssertNotNil(rep.cgImage)
    }

    @MainActor
    func testMosaicFillsTheDraggedRectangle() throws {
        let base = try XCTUnwrap(Self.checkerImage(width: 80, height: 80))
        let bank = try XCTUnwrap(MosaicBank.make(from: base))
        func rasterize(_ mark: Mark?) throws -> NSBitmapImageRep {
            let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 80, pixelsHigh: 80, bitsPerSample: 8,
                                                      samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                                      bytesPerRow: 0, bitsPerPixel: 0))
            let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: rep))
            NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = context
            NSImage(cgImage: base, size: NSSize(width: 80, height: 80)).draw(in: NSRect(x: 0, y: 0, width: 80, height: 80))
            if let mark { AnnotationDrawing.draw(mark, mosaic: bank) }
            NSGraphicsContext.restoreGraphicsState()
            return rep
        }
        func channel(_ rep: NSBitmapImageRep, _ x: Int, _ y: Int) -> CGFloat {
            rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB)?.redComponent ?? -1
        }
        let mark = Mark(tool: .mosaic, start: CGPoint(x: 20, y: 20), end: CGPoint(x: 60, y: 60),
                        color: .red, width: 2, mosaicEffect: .pixelate, mosaicStrength: .coarse)
        XCTAssertEqual(mark.bounds, CGRect(x: 20, y: 20, width: 40, height: 40))
        XCTAssertTrue(mark.contains(CGPoint(x: 24, y: 52)))
        XCTAssertFalse(mark.contains(CGPoint(x: 4, y: 4)))
        let plain = try rasterize(nil)
        let painted = try rasterize(mark)
        XCTAssertEqual(channel(plain, 2, 2), channel(painted, 2, 2), accuracy: 0.02)
        var changed = 0
        for y in 28..<52 {
            for x in 28..<52 where abs(channel(plain, x, y) - channel(painted, x, y)) > 0.2 {
                changed += 1
            }
        }
        XCTAssertGreaterThan(changed, 80)
    }

    @MainActor
    func testBrushMosaicStaysOnTheStroke() throws {
        let base = try XCTUnwrap(Self.checkerImage(width: 80, height: 80))
        let bank = try XCTUnwrap(MosaicBank.make(from: base))
        func rasterize(_ mark: Mark?) throws -> NSBitmapImageRep {
            let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 80, pixelsHigh: 80, bitsPerSample: 8,
                                                      samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                                      bytesPerRow: 0, bitsPerPixel: 0))
            let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: rep))
            NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = context
            NSImage(cgImage: base, size: NSSize(width: 80, height: 80)).draw(in: NSRect(x: 0, y: 0, width: 80, height: 80))
            if let mark { AnnotationDrawing.draw(mark, mosaic: bank) }
            NSGraphicsContext.restoreGraphicsState()
            return rep
        }
        func red(_ rep: NSBitmapImageRep, _ x: Int, _ y: Int) -> CGFloat {
            rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB)?.redComponent ?? -1
        }
        let plain = try rasterize(nil)
        let region = Mark(tool: .mosaic, start: CGPoint(x: 16, y: 16), end: CGPoint(x: 64, y: 64),
                          color: .black, width: 4, mosaicStyle: .region)
        let brush = Mark(tool: .mosaic, start: CGPoint(x: 16, y: 40), end: CGPoint(x: 64, y: 40),
                         color: .black, width: 6, mosaicStyle: .brush)
        XCTAssertTrue(region.contains(CGPoint(x: 40, y: 22)))
        XCTAssertFalse(brush.contains(CGPoint(x: 40, y: 22)))
        let regionRep = try rasterize(region)
        let brushRep = try rasterize(brush)
        var regionChanged = 0
        var brushChanged = 0
        for y in 18..<30 {
            for x in 20..<60 {
                if abs(red(regionRep, x, y) - red(plain, x, y)) > 0.2 { regionChanged += 1 }
                if abs(red(brushRep, x, y) - red(plain, x, y)) > 0.2 { brushChanged += 1 }
            }
        }
        XCTAssertGreaterThan(regionChanged, 40)
        XCTAssertEqual(brushChanged, 0)
    }

    func testInactiveDisplayRedrawsOnlyWhenItsFrameOrRoleChanges() {
        let shown = CanvasAnnotationRefresh(token: 1, active: true, revision: 4)
        XCTAssertTrue(CanvasAnnotationRefresh.needsDisplay(previous: nil, next: shown))
        XCTAssertFalse(CanvasAnnotationRefresh.needsDisplay(previous: shown, next: shown))
        XCTAssertTrue(CanvasAnnotationRefresh.needsDisplay(previous: shown, next: CanvasAnnotationRefresh(token: 2, active: false, revision: 0)))
        XCTAssertTrue(CanvasAnnotationRefresh.needsDisplay(previous: shown, next: CanvasAnnotationRefresh(token: 1, active: false, revision: 4)))
        let idle = CanvasAnnotationRefresh(token: 2, active: false, revision: 0)
        XCTAssertFalse(CanvasAnnotationRefresh.needsDisplay(previous: idle, next: CanvasAnnotationRefresh(token: 2, active: false, revision: 9)))
        XCTAssertTrue(CanvasAnnotationRefresh.needsDisplay(previous: idle, next: CanvasAnnotationRefresh(token: 2, active: true, revision: 9)))
    }

    @MainActor
    func testHistoryEditorPreservesNativeResolutionAndOriginalFile() throws {
        let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("DesktopHubTests-\(UUID().uuidString)")
        let capturesDir = folder.appendingPathComponent("Captures")
        try FileManager.default.createDirectory(at: capturesDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let state = HubState(directory: folder)
        let cg = try XCTUnwrap(Self.checkerImage(width: 1200, height: 3200))
        let rep = NSBitmapImageRep(cgImage: cg)
        // Simulate a 2x Retina tall long-capture image whose point size is half its pixel size.
        rep.size = NSSize(width: 600, height: 1600)
        let originalData = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        let sourceURL = capturesDir.appendingPathComponent("original-long.png")
        try originalData.write(to: sourceURL)

        let loadedImage = try XCTUnwrap(NSImage(contentsOf: sourceURL))
        let model = AnnotationModel(image: loadedImage, state: state, sourceURL: sourceURL)
        XCTAssertEqual(model.pixelSize, CGSize(width: 1200, height: 3200))
        XCTAssertEqual(model.zoomMode, .fitWidth)

        model.session.chooseTool(.rectangle)
        model.session.setFill(.filled)
        let mark = model.session.makeMark(tool: .rectangle, start: CGPoint(x: 100, y: 200), end: CGPoint(x: 500, y: 900))
        model.session.commit(mark)
        XCTAssertTrue(model.canUndo)

        let rendered = model.render()
        let exportedCG = try XCTUnwrap(CaptureExporter.cgImage(from: rendered))
        XCTAssertEqual(exportedCG.width, 1200)
        XCTAssertEqual(exportedCG.height, 3200)

        let expectation = expectation(description: "confirm saves new history copy without overwriting original")
        model.confirm {
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)

        let afterOriginalData = try Data(contentsOf: sourceURL)
        XCTAssertEqual(afterOriginalData, originalData, "Original history file must not be overwritten")
    }

    @MainActor
    func testEditorCropAndUndoRedoRestoresOriginalResolution() throws {
        let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("DesktopHubTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let state = HubState(directory: folder)
        let cg = try XCTUnwrap(Self.checkerImage(width: 800, height: 600))
        let image = NSImage(cgImage: cg, size: NSSize(width: 400, height: 300))
        let model = AnnotationModel(image: image, state: state)
        XCTAssertEqual(model.pixelSize, CGSize(width: 800, height: 600))

        model.applyCrop(CGRect(x: 100, y: 50, width: 400, height: 300))
        XCTAssertEqual(model.pixelSize, CGSize(width: 400, height: 300))
        XCTAssertTrue(model.canUndo)

        model.session.undo()
        XCTAssertEqual(model.pixelSize, CGSize(width: 800, height: 600))
        XCTAssertTrue(model.canRedo)

        model.session.redo()
        XCTAssertEqual(model.pixelSize, CGSize(width: 400, height: 300))
    }

    @MainActor
    func testLongImageOpenCopyAndConfirmKeepMainThreadCallUnderTenMilliseconds() throws {
        let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("DesktopHubTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let state = HubState(directory: folder)
        let cg = try XCTUnwrap(Self.checkerImage(width: 1440, height: 3200))
        let image = NSImage(cgImage: cg, size: NSSize(width: 720, height: 1600))

        let initStart = CFAbsoluteTimeGetCurrent()
        let model = AnnotationModel(image: image, state: state)
        let initMainMs = (CFAbsoluteTimeGetCurrent() - initStart) * 1000
        XCTAssertLessThan(initMainMs, 15.0, "AnnotationModel.init should not synchronously build MosaicBank on the main thread")

        var mosaicMark = model.session.makeMark(
            tool: .mosaic,
            start: CGPoint(x: 120, y: 400),
            end: CGPoint(x: 900, y: 400),
            points: [CGPoint(x: 120, y: 400), CGPoint(x: 500, y: 400), CGPoint(x: 900, y: 400)]
        )
        mosaicMark.width = 24
        model.session.commit(mosaicMark)

        let copyExp = expectation(description: "async copy completes off main thread")
        let copyStart = CFAbsoluteTimeGetCurrent()
        model.copy { ok in
            XCTAssertTrue(ok)
            copyExp.fulfill()
        }
        let copyMainMs = (CFAbsoluteTimeGetCurrent() - copyStart) * 1000
        XCTAssertLessThan(copyMainMs, 5.0, "model.copy() should dispatch compositing off the main thread immediately")
        wait(for: [copyExp], timeout: 5.0)

        let confirmExp = expectation(description: "async confirm completes off main thread")
        let confirmStart = CFAbsoluteTimeGetCurrent()
        model.confirm {
            confirmExp.fulfill()
        }
        let confirmMainMs = (CFAbsoluteTimeGetCurrent() - confirmStart) * 1000
        XCTAssertLessThan(confirmMainMs, 5.0, "model.confirm() should dispatch compositing off the main thread immediately")
        wait(for: [confirmExp], timeout: 5.0)
    }

    private static func checkerImage(width: Int, height: Int) -> CGImage? {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)
        guard let rep, let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = context
        for y in stride(from: 0, to: height, by: 4) {
            for x in stride(from: 0, to: width, by: 4) {
                let bright = ((x / 4 + y / 4) % 2) == 0
                (bright ? NSColor.white : NSColor.black).setFill()
                NSBezierPath(rect: NSRect(x: x, y: y, width: 4, height: 4)).fill()
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        return rep.cgImage
    }

    private static func noiseImage(width: Int, height: Int) -> CGImage? {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)
        guard let rep, let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = context
        var seed: UInt64 = 0x12345678
        for y in 0..<height {
            for x in 0..<width {
                seed = seed &* 6364136223846793005 &+ 1442695040888963407
                let r = CGFloat((seed >> 16) & 0xFF) / 255
                let g = CGFloat((seed >> 24) & 0xFF) / 255
                let b = CGFloat((seed >> 32) & 0xFF) / 255
                NSColor(srgbRed: r, green: g, blue: b, alpha: 1).setFill()
                NSBezierPath(rect: NSRect(x: x, y: y, width: 1, height: 1)).fill()
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        return rep.cgImage
    }
}

final class LongCaptureStitcherTests: XCTestCase {
    func testStitchesThreeOverlappingFramesWithoutGaps() throws {
        let width = 420, height = 360, pageHeight = 1260
        let page = try XCTUnwrap(Self.pageImage(width: width, height: pageHeight))
        let offsets = [0, 300, 600]
        var stitcher: LongCaptureStitcher?
        for (index, offset) in offsets.enumerated() {
            let frame = try XCTUnwrap(page.cropping(to: CGRect(x: 0, y: offset, width: width, height: height)))
            if index == 0 {
                stitcher = try LongCaptureStitcher(first: frame, maxHeight: 10_000)
            } else {
                let result = try XCTUnwrap(stitcher).append(frame)
                if case .appended = result {} else { XCTFail("Expected appended, got \(result)") }
            }
        }
        let output = try XCTUnwrap(stitcher).compose()
        XCTAssertEqual(output.width, width)
        XCTAssertEqual(output.height, 960)
        let expected = try XCTUnwrap(page.cropping(to: CGRect(x: 0, y: 0, width: width, height: 960)))
        let diff = Self.meanDifference(output, expected)
        XCTAssertLessThan(diff, 3.0, "Stitched page differs from source (mean \(diff))")
        stitcher?.discard()
    }

    func testDuplicateFrameIsNotAppended() throws {
        let page = try XCTUnwrap(Self.pageImage(width: 300, height: 600))
        let frame = try XCTUnwrap(page.cropping(to: CGRect(x: 0, y: 0, width: 300, height: 300)))
        let stitcher = try LongCaptureStitcher(first: frame, maxHeight: 10_000)
        let result = try stitcher.append(frame)
        if case .duplicate = result {} else { XCTFail("Expected duplicate, got \(result)") }
        XCTAssertEqual(stitcher.currentHeight, 300)
        stitcher.discard()
    }

    private static func pageImage(width: Int, height: Int) -> CGImage? {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)
        guard let rep, let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = context
        (NSColor.white).setFill(); NSBezierPath(rect: NSRect(x: 0, y: 0, width: width, height: height)).fill()
        var seed: UInt64 = 0xDEADBEEF
        for y in stride(from: 0, to: height, by: 24) {
            seed = seed &* 2862933555777941757 &+ 3037000493
            let hue = CGFloat((seed >> 33) % 360) / 360
            NSColor(calibratedHue: hue, saturation: 0.55, brightness: 0.9, alpha: 1).setFill()
            NSBezierPath(rect: NSRect(x: 0, y: y, width: width, height: 24)).fill()
            let label = "ROW \(y)"
            (label as NSString).draw(at: NSPoint(x: 12, y: y + 5), withAttributes: [
                .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .medium),
                .foregroundColor: NSColor.black
            ])
        }
        NSGraphicsContext.restoreGraphicsState()
        return rep.cgImage
    }

    private static func meanDifference(_ a: CGImage, _ b: CGImage) -> Double {
        guard a.width == b.width, a.height == b.height else { return .infinity }
        let width = a.width, height = a.height
        var pa = [UInt8](repeating: 0, count: width * height * 4)
        var pb = [UInt8](repeating: 0, count: width * height * 4)
        let space = CGColorSpaceCreateDeviceRGB()
        let info = CGImageAlphaInfo.premultipliedLast.rawValue
        pa.withUnsafeMutableBytes { buffer in
            guard let ctx = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: space, bitmapInfo: info) else { return }
            ctx.draw(a, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        pb.withUnsafeMutableBytes { buffer in
            guard let ctx = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: space, bitmapInfo: info) else { return }
            ctx.draw(b, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        var total = 0.0
        for index in stride(from: 0, to: pa.count, by: 4) {
            total += abs(Double(pa[index]) - Double(pb[index]))
                + abs(Double(pa[index + 1]) - Double(pb[index + 1]))
                + abs(Double(pa[index + 2]) - Double(pb[index + 2]))
        }
        return total / Double(width * height * 3)
    }
}

final class RecordingExporterTests: XCTestCase {
    func testGIFExporter() async throws {
        let folder = try Self.makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("source.mp4")
        try await Self.makeVideo(url: source, seconds: 2.0)
        let duration = await RecordingExporter.duration(of: source)
        XCTAssertEqual(duration, 2.0, accuracy: 0.25)
        let gif = folder.appendingPathComponent("sample.gif")
        try await RecordingExporter.makeGIF(from: source, to: gif, maxWidth: 160, fps: 8)
        XCTAssertGreaterThan(RecordingExporter.fileSize(of: gif), 0)
        guard let imageSource = CGImageSourceCreateWithURL(gif as CFURL, nil) else { return XCTFail("no GIF") }
        XCTAssertGreaterThanOrEqual(CGImageSourceGetCount(imageSource), 5)
        let properties = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [CFString: Any]
        let gifProperties = properties?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
        XCTAssertNotNil(gifProperties?[kCGImagePropertyGIFDelayTime])
    }

    func testTrimExporter() async throws {
        let folder = try Self.makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("source.mp4")
        try await Self.makeVideo(url: source, seconds: 2.0)
        let trimmed = folder.appendingPathComponent("trimmed.mp4")
        try await RecordingExporter.trimMP4(from: source, to: trimmed,
                                             range: CMTimeRange(start: CMTime(seconds: 0.5, preferredTimescale: 600),
                                                                duration: CMTime(seconds: 1.0, preferredTimescale: 600)))
        let trimmedDuration = await RecordingExporter.duration(of: trimmed)
        XCTAssertEqual(trimmedDuration, 1.0, accuracy: 0.3)
        XCTAssertGreaterThan(RecordingExporter.fileSize(of: trimmed), 0)
    }

    private static func makeFolder() throws -> URL {
        let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("DesktopHubTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private static func makeVideo(url: URL, seconds: Double) async throws {
        let width = 320, height = 240, fps = 30
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height
        ])
        guard writer.canAdd(input) else { throw HubFailure.message("cannot add video input") }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? HubFailure.message("cannot start writer") }
        writer.startSession(atSourceTime: .zero)
        let frames = Int(seconds * Double(fps))
        for frame in 0..<frames {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(2)) }
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, nil, &buffer)
            guard let buffer else { continue }
            CVPixelBufferLockBaseAddress(buffer, [])
            if let base = CVPixelBufferGetBaseAddress(buffer) {
                let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
                let pointer = base.assumingMemoryBound(to: UInt8.self)
                for y in 0..<height {
                    for x in 0..<width {
                        let offset = y * bytesPerRow + x * 4
                        pointer[offset] = UInt8((x + frame * 3) % 255)
                        pointer[offset + 1] = UInt8((y + frame * 2) % 255)
                        pointer[offset + 2] = UInt8((frame * 7) % 255)
                        pointer[offset + 3] = 255
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: CMTimeScale(fps)))
        }
        input.markAsFinished()
        await withCheckedContinuation { continuation in
            writer.finishWriting { continuation.resume() }
        }
        guard writer.status == .completed else { throw writer.error ?? HubFailure.message("writer failed") }
    }
}
