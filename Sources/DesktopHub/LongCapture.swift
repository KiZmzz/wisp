import AppKit
import SwiftUI
import ScreenCaptureKit
import ImageIO
import UniformTypeIdentifiers
import HubCore

/// Vertical stitcher for scrolling captures.
///
/// Frames are compared after a grayscale downscale. A shift `d` means the page
/// moved up by `d` pixels, so the bottom `d` rows of the new frame are appended.
/// Strips are written to the temporary directory as soon as they are known,
/// keeping memory bounded even for long pages.
final class LongCaptureStitcher {
    enum AppendResult {
        case first(totalHeight: Int)
        case appended(shift: Int, totalHeight: Int)
        case duplicate
        case noOverlap(score: Double)
        case limit
    }
    let width: Int
    let height: Int
    let maxHeight: Int
    let directory: URL
    private var previous: CGImage
    private var previousGray: GrayFrame
    private var totalHeight: Int
    private var strips: [(offset: Int, url: URL)] = []
    private var frameCount = 1

    private struct GrayFrame { let width: Int; let height: Int; let bytes: [UInt8]; let edges: [UInt8]; var heightFull: Int? = nil }

    init(first: CGImage, maxHeight: Int) throws {
        width = first.width; height = first.height; self.maxHeight = max(maxHeight, height)
        previous = first
        previousGray = Self.gray(first)
        totalHeight = first.height
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("DesktopHubLongCapture-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("strip-000.png")
        try Self.writePNG(first, to: url)
        strips.append((0, url))
    }

    var currentHeight: Int { totalHeight }
    var frames: Int { frameCount }

    func append(_ frame: CGImage, expectedShift: Int? = nil) throws -> AppendResult {
        guard frame.width == width, frame.height == height else { return .noOverlap(score: 1) }
        frameCount += 1
        let currentGray = Self.gray(frame)
        if Self.meanDifference(previousGray, currentGray) < 1.5 {
            previous = frame; previousGray = currentGray
            return .duplicate
        }
        guard let match = Self.match(previous: previousGray, current: currentGray, expectedShift: expectedShift) else {
            return .noOverlap(score: 1)
        }
        if match.shift <= 1 {
            previous = frame; previousGray = currentGray
            return .duplicate
        }
        let shift = max(1, Int((Double(match.shift) * Double(height) / Double(previousGray.height)).rounded()))
        PerfLog.mark("longcapture.match", "expected=\(expectedShift ?? -1) shift=\(shift) score=\(String(format: "%.2f", match.score))")
        guard shift < height - 12 else {
            return .noOverlap(score: match.score)
        }
        guard totalHeight + shift <= maxHeight else { return .limit }
        guard let newRows = frame.cropping(to: CGRect(x: 0, y: height - shift, width: width, height: shift)) else {
            return .noOverlap(score: match.score)
        }
        let url = directory.appendingPathComponent(String(format: "strip-%03d.png", strips.count))
        try Self.writePNG(newRows, to: url)
        strips.append((totalHeight, url))
        totalHeight += shift
        previous = frame; previousGray = currentGray
        return .appended(shift: shift, totalHeight: totalHeight)
    }

    func compose() throws -> CGImage {
        guard let first = strips.first else { throw HubFailure.message("没有可拼接的画面。") }
        guard strips.count > 1 else {
            guard let image = CGImageSourceCreateWithURL(first.url as CFURL, nil).flatMap({ CGImageSourceCreateImageAtIndex($0, 0, nil) }) else {
                throw HubFailure.message("无法读取长截图。")
            }
            return image
        }
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: totalHeight,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: rep) else {
            throw HubFailure.message("无法创建长截图画布。")
        }
        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = context
        NSColor.clear.setFill(); NSBezierPath(rect: CGRect(x: 0, y: 0, width: width, height: totalHeight)).fill()
        for strip in strips {
            guard let source = CGImageSourceCreateWithURL(strip.url as CFURL, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { continue }
            let rect = CGRect(x: 0, y: totalHeight - strip.offset - image.height, width: image.width, height: image.height)
            NSImage(cgImage: image, size: CGSize(width: image.width, height: image.height)).draw(in: rect)
        }
        NSGraphicsContext.restoreGraphicsState()
        guard let output = rep.cgImage else { throw HubFailure.message("无法生成长截图。") }
        return output
    }

    func discard() {
        try? FileManager.default.removeItem(at: directory)
    }

    private static func meanDifference(_ a: GrayFrame, _ b: GrayFrame) -> Double {
        guard a.width == b.width, a.height == b.height, !a.bytes.isEmpty else { return .infinity }
        var total = 0
        var count = 0
        var y = 0
        let stepY = max(1, a.height / 120)
        while y < a.height {
            var x = 0
            let row = y * a.width
            let stepX = max(1, a.width / 90)
            while x < a.width {
                total += abs(Int(a.bytes[row + x]) - Int(b.bytes[row + x])); count += 1; x += stepX
            }
            y += stepY
        }
        return count > 0 ? Double(total) / Double(count) : .infinity
    }

    private static func gray(_ image: CGImage) -> GrayFrame {
        let targetWidth = min(260, max(80, image.width))
        let targetHeight = max(1, Int(Double(image.height) * Double(targetWidth) / Double(image.width)))
        var bytes = [UInt8](repeating: 0, count: targetWidth * targetHeight)
        guard let space = CGColorSpace(name: CGColorSpace.genericGrayGamma2_2),
              let context = CGContext(data: &bytes, width: targetWidth, height: targetHeight, bitsPerComponent: 8,
                                      bytesPerRow: targetWidth, space: space, bitmapInfo: CGImageAlphaInfo.none.rawValue) else {
            return GrayFrame(width: targetWidth, height: targetHeight, bytes: bytes, edges: [UInt8](repeating: 0, count: bytes.count), heightFull: image.height)
        }
        context.interpolationQuality = .low
        context.draw(image, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
        var edges = [UInt8](repeating: 0, count: bytes.count)
        for y in 0..<targetHeight {
            let row = y * targetWidth
            for x in 0..<(targetWidth - 1) {
                edges[row + x] = UInt8(min(255, abs(Int(bytes[row + x]) - Int(bytes[row + x + 1]))))
            }
        }
        return GrayFrame(width: targetWidth, height: targetHeight, bytes: bytes, edges: edges, heightFull: image.height)
    }

    /// Returns the shift in the downscaled frame and its mean absolute error.
    private static func match(previous: GrayFrame, current: GrayFrame, expectedShift: Int?) -> (shift: Int, score: Double)? {
        guard previous.width == current.width, previous.height == current.height else { return nil }
        let width = previous.width, height = previous.height
        guard height > 24 else { return nil }
        let headerSkip = 2
        var minShift = max(2, height / 240)
        var maxShift = height - headerSkip - 12
        if let expectedShift {
            let scaled = Int((Double(expectedShift) * Double(height) / Double(current.heightFull ?? 0)).rounded())
            if scaled > 0 {
                let tolerance = max(12, scaled / 5)
                minShift = max(minShift, scaled - tolerance)
                maxShift = min(maxShift, scaled + tolerance)
            }
        }
        guard maxShift > minShift else { return nil }
        let stepX = max(1, width / 120)
        let stepY = max(1, (height - headerSkip) / 150)
        var bestShift = 0
        var bestScore = Double.infinity
        var secondScore = Double.infinity

        for shift in minShift...maxShift {
            let overlap = height - shift - headerSkip
            guard overlap > 8 else { continue }
            var pixelTotal = 0, edgeTotal = 0, count = 0
            var y = 0
            while y < overlap {
                let previousRow = (shift + headerSkip + y) * width
                let currentRow = (headerSkip + y) * width
                var x = 0
                while x < width {
                    pixelTotal += abs(Int(previous.bytes[previousRow + x]) - Int(current.bytes[currentRow + x]))
                    edgeTotal += abs(Int(previous.edges[previousRow + x]) - Int(current.edges[currentRow + x]))
                    count += 1; x += stepX
                }
                y += stepY
            }
            guard count > 0 else { continue }
            let score = (Double(pixelTotal) / Double(count)) * 0.35 + Double(edgeTotal) / Double(count)
            if score < bestScore {
                secondScore = bestScore
                bestScore = score; bestShift = shift
            } else if score < secondScore {
                secondScore = score
            }
        }
        guard bestShift > 0, bestScore < 26 else { return nil }
        if let expectedShift, expectedShift > 0 {
            let scaled = Int((Double(expectedShift) * Double(height) / Double(current.heightFull ?? current.height)).rounded())
            if scaled > 0, abs(bestShift - scaled) > max(18, scaled / 5) { return nil }
        }
        // A flat image matches many shifts equally well; refuse to guess.
        if secondScore.isFinite, secondScore < bestScore * 1.06, bestScore > 3 { return nil }
        return (bestShift, bestScore)
    }

    private static func writePNG(_ image: CGImage, to url: URL) throws {
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw HubFailure.message("无法写入长截图临时文件。")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw HubFailure.message("无法写入长截图临时文件。")
        }
    }
}

@MainActor
final class LongCaptureStatus: ObservableObject {
    @Published var message = ""
    @Published var frames = 0
    @Published var height = 0
    @Published var autoScroll = false
    @Published var seconds = 0
}

@MainActor
final class LongCaptureController: ObservableObject {
    let state: HubState
    private(set) var onFinish: ((NSImage) -> Void)?
    private var onNotice: ((String) -> Void)?
    private var status = LongCaptureStatus()
    private var hud: LongCaptureHUD?
    private var task: Task<Void, Never>?
    private var engine: LongCaptureEngine?
    private var activeScreen: OverlayScreen?
    private var activeSelection = CGRect.zero
    private var stopRequested = false
    private var cancelRequested = false
    private var savedMouse: CGPoint?
    private var generation = 0
    private var keyMonitor: Any?
    private(set) var isRunning = false

    init(state: HubState) { self.state = state }

    func start(screen: OverlayScreen, selection: CGRect, onFinish: @escaping (NSImage) -> Void,
               onNotice: @escaping (String) -> Void) {
        guard !isRunning, state.enabled(.capture), selection.width > 8, selection.height > 8 else { return }
        isRunning = true
        generation += 1
        self.onFinish = onFinish; self.onNotice = onNotice
        activeScreen = screen; activeSelection = selection
        stopRequested = false; cancelRequested = false
        status = LongCaptureStatus()
        status.autoScroll = Permissions.accessibility
        status.message = status.autoScroll ? state.text("滚动鼠标开始截长图", "Scroll to capture") : state.text("请手动滚动内容，停止后自动拼接", "Scroll manually; stop to stitch")
        hud = LongCaptureHUD(state: state, status: status,
                             stop: { [weak self] in self?.stop() },
                             cancel: { [weak self] in self?.cancel() })
        hud?.show(screen: screen, selection: selection)
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            if event.keyCode == 53 { self.cancel(); return nil }
            if event.keyCode == 36 || event.keyCode == 76 { self.stop(); return nil }
            return event
        }
        let pixelWidth = max(1, Int(selection.width * screen.scale))
        let minimumHeight = max(2, Int((selection.height * screen.scale).rounded()))
        let maxHeight = max(minimumHeight, min(30_000, max(2_000, 64_000_000 / pixelWidth)))
        let run = Task { [weak self] in
            guard let self else { return }
            await self.run(screen: screen, selection: selection, maxHeight: maxHeight)
        }
        task = run
    }

    func stop() { stopRequested = true }
    func cancel() { cancelRequested = true; stopRequested = true }

    private func run(screen: OverlayScreen, selection: CGRect, maxHeight: Int) async {
        let started = Date()
        var noChange = 0
        var autoScroll = Permissions.accessibility
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let number = NSScreen.screens.first(where: {
                (($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value) == screen.id
            })?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
            let display = content.displays.first(where: { $0.displayID == number.uint32Value }) else {
                throw HubFailure.message(state.text("找不到要截取的显示器。", "The display to capture could not be found."))
            }
            let excludedIDs = await MainActor.run {
                Set(NSApp.windows.filter { $0.sharingType == .none || $0.level == .screenSaver }.map { CGWindowID($0.windowNumber) })
            }
            let excludedWindows = content.windows.filter { excludedIDs.contains($0.windowID) }
            let filter = SCContentFilter(display: display, excludingWindows: excludedWindows)
            let sourceRect = CaptureGeometry.displaySourceRect(selection: selection, screenHeight: screen.size.height)
            let pixelWidth = max(2, Int((sourceRect.width * screen.scale).rounded()))
            let pixelHeight = max(2, Int((sourceRect.height * screen.scale).rounded()))
            let configuration = SCStreamConfiguration()
            configuration.sourceRect = sourceRect
            configuration.width = pixelWidth
            configuration.height = pixelHeight
            configuration.showsCursor = false
            configuration.captureResolution = .best

            if autoScroll {
                savedMouse = NSEvent.mouseLocation
                let primary = NSScreen.screens.first(where: { $0.frame.origin == .zero }) ?? NSScreen.screens.first
                let center = CGPoint(x: screen.frame.minX + selection.midX, y: screen.frame.minY + selection.midY)
                CGWarpMouseCursorPosition(CGPoint(x: center.x, y: (primary?.frame.height ?? 0) - center.y))
            }

            var firstImage: CGImage?
            for _ in 0..<3 where firstImage == nil {
                firstImage = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
                if firstImage == nil { try? await Task.sleep(for: .milliseconds(160)) }
            }
            guard let first = firstImage else { throw HubFailure.message(state.text("无法读取选区内容。", "Could not read the selected region.")) }
            let stitcher = try LongCaptureStitcher(first: first, maxHeight: maxHeight)
            let engine = LongCaptureEngine(stitcher: stitcher)
            self.engine = engine
            let initial = await engine.snapshot()
            status.frames = initial.frames
            status.height = initial.height

            while !stopRequested, !cancelRequested {
                if Date().timeIntervalSince(started) > 120 {
                    status.message = state.text("已达到长截图时间上限，正在拼接。", "Time limit reached; stitching.")
                    break
                }
                var expectedShift: Int?
                if autoScroll {
                    let points = max(24, min(180, selection.height * 0.45))
                    postScroll(screen: screen, selection: selection, points: points)
                    expectedShift = Int((points * screen.scale).rounded())
                }
                try? await Task.sleep(for: autoScroll ? .milliseconds(420) : .milliseconds(360))
                guard !stopRequested, !cancelRequested else { break }
                guard let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration) else {
                    status.message = state.text("读取画面失败，正在保留已捕获部分。", "Could not read a frame; keeping what was captured.")
                    break
                }
                let result = try await engine.append(image, expectedShift: expectedShift)
                let snapshot = await engine.snapshot()
                status.frames = snapshot.frames
                status.height = snapshot.height
                status.seconds = Int(Date().timeIntervalSince(started))
                switch result {
                case .first, .appended:
                    noChange = 0
                    status.message = state.text("正在捕获长截图…", "Capturing…")
                case .duplicate:
                    noChange += 1
                    status.message = state.text("等待内容滚动…", "Waiting for scrolling…")
                    if autoScroll, noChange >= 8 {
                        status.message = state.text("未检测到滚动，正在拼接已捕获部分。", "No scrolling detected; stitching what was captured.")
                        stopRequested = true
                    }
                case .noOverlap:
                    noChange += 1
                    status.message = state.text("未检测到可拼接的重叠区域，请向下滚动。", "No overlap detected; scroll down.")
                    if autoScroll, noChange >= 6 { stopRequested = true }
                case .limit:
                    status.message = state.text("已达到长截图尺寸上限，正在拼接。", "Size limit reached; stitching.")
                    stopRequested = true
                }
            }
            await complete(cancelled: cancelRequested)
        } catch {
            await complete(cancelled: cancelRequested, error: error)
        }
    }

    private func complete(cancelled: Bool, error: Error? = nil) async {
        guard isRunning else { return }
        isRunning = false
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        hud?.hide(); hud = nil
        restoreMouse()
        let engine = self.engine; self.engine = nil
        let statusFrames = status.frames, statusHeight = status.height
        if cancelled {
            await engine?.discard()
            onNotice?(state.text("长截图已取消。", "Scrolling capture cancelled."))
            return
        }
        var image: CGImage?
        var composeError: Error?
        if let engine {
            do { image = try await engine.compose() } catch { composeError = error }
        }
        await engine?.discard()
        if let image {
            let nsImage = NSImage(cgImage: image, size: CGSize(width: image.width, height: image.height))
            PerfLog.mark("longcapture.finish", "frames=\(statusFrames) height=\(statusHeight) size=\(image.width)x\(image.height)")
            onFinish?(nsImage)
        } else {
            let message = composeError?.localizedDescription ?? error?.localizedDescription ?? state.text("长截图没有捕获到内容。", "Scrolling capture did not capture any content.")
            onNotice?(message)
        }
        onFinish = nil; onNotice = nil; activeScreen = nil
    }

    private func restoreMouse() {
        guard let savedMouse, let primary = NSScreen.screens.first(where: { $0.frame.origin == .zero }) ?? NSScreen.screens.first else { return }
        CGWarpMouseCursorPosition(CGPoint(x: savedMouse.x, y: primary.frame.height - savedMouse.y))
        self.savedMouse = nil
    }

    private func postScroll(screen: OverlayScreen, selection: CGRect, points: CGFloat) {
        guard let primary = NSScreen.screens.first(where: { $0.frame.origin == .zero }) ?? NSScreen.screens.first else { return }
        let center = CGPoint(x: screen.frame.minX + selection.midX, y: screen.frame.minY + selection.midY)
        guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                  wheel1: -Int32(points), wheel2: 0, wheel3: 0) else { return }
        event.location = CGPoint(x: center.x, y: primary.frame.height - center.y)
        event.post(tap: .cghidEventTap)
    }
}

actor LongCaptureEngine {
    private let stitcher: LongCaptureStitcher
    init(stitcher: LongCaptureStitcher) { self.stitcher = stitcher }
    func append(_ image: CGImage, expectedShift: Int?) throws -> LongCaptureStitcher.AppendResult { try stitcher.append(image, expectedShift: expectedShift) }
    func snapshot() -> (frames: Int, height: Int) { (stitcher.frames, stitcher.currentHeight) }
    func finish() { }
    func compose() throws -> CGImage { try stitcher.compose() }
    func discard() { stitcher.discard() }
}

@MainActor
final class LongCaptureHUD {
    private var panel: NSPanel?
    private var outline: NSPanel?
    private let state: HubState
    private let status: LongCaptureStatus
    private let stopAction: () -> Void
    private let cancelAction: () -> Void

    init(state: HubState, status: LongCaptureStatus, stop: @escaping () -> Void, cancel: @escaping () -> Void) {
        self.state = state; self.status = status; self.stopAction = stop; self.cancelAction = cancel
    }

    func show(screen: OverlayScreen, selection: CGRect) {
        hide()
        let outlinePanel = KeyPanel(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        outlinePanel.level = .screenSaver
        outlinePanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        outlinePanel.isOpaque = false; outlinePanel.backgroundColor = .clear; outlinePanel.hasShadow = false
        outlinePanel.ignoresMouseEvents = true; outlinePanel.sharingType = .none
        outlinePanel.isReleasedWhenClosed = false
        let view = RegionOutlineView(frame: CGRect(origin: .zero, size: screen.size), selection: selection)
        outlinePanel.contentView = view
        outlinePanel.setFrame(screen.frame, display: false)
        outlinePanel.orderFrontRegardless()
        outline = outlinePanel

        let size = NSSize(width: 360, height: 54)
        let origin = CaptureGeometry.hudOrigin(region: selection, size: size, within: CGRect(origin: .zero, size: screen.size))
        let host = KeyPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        host.level = .screenSaver
        host.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        host.isOpaque = false; host.backgroundColor = .clear; host.hasShadow = true
        host.sharingType = .none; host.isReleasedWhenClosed = false
        host.contentView = NSHostingView(rootView: LongCaptureHUDView(state: state, status: status, stop: stopAction, cancel: cancelAction))
        host.setFrame(NSRect(x: screen.frame.minX + origin.x, y: screen.frame.minY + origin.y, width: size.width, height: size.height), display: false)
        host.orderFrontRegardless()
        panel = host
    }

    func hide() {
        panel?.contentView = nil; panel?.close(); panel = nil
        outline?.close(); outline = nil
    }
}

private struct LongCaptureHUDView: View {
    let state: HubState
    @ObservedObject var status: LongCaptureStatus
    var stop: () -> Void
    var cancel: () -> Void
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: status.autoScroll ? "arrow.down.circle" : "hand.draw")
                .font(.system(size: 15, weight: .semibold)).foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 1) {
                Text(status.message).font(.system(size: 11, weight: .medium)).lineLimit(1)
                Text("\(status.frames) 帧 · \(status.height) px · \(status.seconds)s").font(.system(size: 10).monospacedDigit()).foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            Button(state.text("停止", "Stop"), action: stop).buttonStyle(.borderedProminent).controlSize(.small)
            Button(state.text("取消", "Cancel"), action: cancel).buttonStyle(.bordered).controlSize(.small)
        }
        .padding(.horizontal, 12).frame(width: 360, height: 54)
        .hubGlassSurface(in: RoundedRectangle(cornerRadius: 14, style: .continuous), showsRim: true, shadowRadius: 12, shadowY: 4)
    }
}

private final class RegionOutlineView: NSView {
    private let selection: CGRect
    init(frame: NSRect, selection: CGRect) { self.selection = selection; super.init(frame: frame) }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.controlAccentColor.setStroke()
        let border = NSBezierPath(rect: selection); border.lineWidth = 2; border.stroke()
    }
}
