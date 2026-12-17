import AppKit
import CryptoKit

/// On-demand diagnostic for the intermittent resize cursor over the bar.
///
/// The cursor changing to the up/down arrow has never been reproduced under a probe, so this
/// records evidence instead of guessing: when the pointer is on the bar and the system cursor
/// is *not* the arrow, it writes the pointer position, the cursor, the window and view under
/// it, the drag state, and the system Dock's window at that point.
///
/// Off unless `DESKTOPHUB_CURSOR_WATCH` is set. Even then it samples at most 20 times a
/// second, and only logs when the observed cursor changes — a normal session with the flag
/// unset does no work at all.
@MainActor
final class CursorWatch {
    private weak var controller: DockController?
    private var monitor: Any?
    private var timer: Timer?
    private var lastCursor = "arrow"
    private var lastLog = Date.distantPast
    private(set) var samples = 0
    private(set) var anomalies = 0
    private var started = false

    /// One line for the acceptance report.
    var summary: String { "samples=\(samples) anomalies=\(anomalies) started=\(started)" }

    init(controller: DockController) { self.controller = controller }

    var enabled: Bool { BenchConfig.value("DESKTOPHUB_CURSOR_WATCH") != nil }

    func start() {
        guard enabled, !started else { return }
        started = true
        // Sampling on a timer rather than on every mouse event keeps this cheap and also
        // catches the case where the cursor changes without the pointer moving.
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sample() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        PerfLog.mark("cursor.watch", "started interval=50ms")
        // Reference table: the same fingerprint is logged for an anomaly, so the two can be
        // compared without guessing from the name.
        for (label, cursor) in [("arrow", NSCursor.arrow), ("resizeUpDown", NSCursor.resizeUpDown),
                                ("resizeLeftRight", NSCursor.resizeLeftRight), ("resizeUp", NSCursor.resizeUp),
                                ("resizeDown", NSCursor.resizeDown), ("resizeLeft", NSCursor.resizeLeft),
                                ("resizeRight", NSCursor.resizeRight), ("openHand", NSCursor.openHand),
                                ("pointingHand", NSCursor.pointingHand)] {
            PerfLog.mark("cursor.ref", "\(label) \(Self.fingerprint(cursor))")
        }
    }

    func stop() {
        timer?.invalidate(); timer = nil
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        guard started else { return }
        started = false
        PerfLog.mark("cursor.watch", "stopped samples=\(samples) anomalies=\(anomalies)")
    }

    private func sample() {
        guard let controller else { return }
        samples += 1
        let point = NSEvent.mouseLocation
        guard let bar = controller.acceptanceBars.values.first(where: { $0.contains(point) }) else {
            lastCursor = "arrow"
            return
        }
        let cursor = NSCursor.currentSystem.map(Self.name) ?? "nil"
        guard cursor != lastCursor else { return }
        lastCursor = cursor
        // Only a non-arrow cursor over our own bar is interesting.
        guard cursor != "arrow" else { return }
        anomalies += 1
        let hit = controller.acceptanceHit(at: point)
        let under = Self.windowUnder(point)
        let drag = DockDragTrace.live
        PerfLog.mark("cursor.anomaly",
                     "point=\(Int(point.x)),\(Int(point.y)) cursor=\(cursor) \(NSCursor.currentSystem.map(Self.fingerprint) ?? "nil") active=\(NSApp.isActive) hit=\(hit.hit) panel=\(hit.panel.map { "\(Int($0.minX)),\(Int($0.minY)),\(Int($0.width))x\(Int($0.height))" } ?? "nil") bar=\(Int(bar.minX)),\(Int(bar.minY)),\(Int(bar.width))x\(Int(bar.height)) drag=\(drag) windowUnder=\(under)")
    }

    /// Topmost window at a screen point, with its owner and level.
    private static func windowUnder(_ point: CGPoint) -> String {
        let height = NSScreen.screens.first?.frame.height ?? 0
        let target = CGPoint(x: point.x, y: height - point.y)
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for info in list {
            guard let bounds = (info[kCGWindowBounds as String] as? NSDictionary).flatMap(CGRect.init(dictionaryRepresentation:)),
                  bounds.contains(target) else { continue }
            let owner = info[kCGWindowOwnerName as String] as? String ?? "?"
            let layer = info[kCGWindowLayer as String] as? Int ?? 0
            let number = info[kCGWindowNumber as String] as? Int ?? 0
            return "\(owner)#\(number)@\(layer)"
        }
        return "none"
    }

    /// Size, hotspot and a digest of the pixels.
    ///
    /// Two cursors can share dimensions and hotspot while drawing different artwork, so the
    /// size pair alone cannot prove the pattern is the same. The digest makes that comparison
    /// possible; it is only computed while the watcher is enabled.
    static func fingerprint(_ cursor: NSCursor) -> String {
        let image = cursor.image
        let base = String(format: "image=%.0fx%.0f hot=%.0f,%.0f", image.size.width, image.size.height,
                          cursor.hotSpot.x, cursor.hotSpot.y)
        guard let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let pixels = rep.bitmapData else {
            return base + " content=unavailable"
        }
        var hasher = SHA256()
        hasher.update(data: Data("\(rep.pixelsWide)x\(rep.pixelsHigh):\(rep.bytesPerRow):".utf8))
        hasher.update(data: Data(bytes: pixels, count: rep.bytesPerRow * rep.pixelsHigh))
        let digest = hasher.finalize().prefix(8).map { String(format: "%02x", $0) }.joined()
        return base + " content=\(digest)"
    }

    /// `NSCursor` has no public name; the identity comparison is what the rest of the app
    /// uses for the same purpose.
    static func name(_ cursor: NSCursor) -> String {
        if let match = known.first(where: { $0.cursor === cursor }) { return match.label }
        // A different instance can carry the same artwork — `NSCursor.arrow` is handed out
        // as several objects. Comparing the image, hotspot and pixel digest avoids calling
        // those anomalies.
        if let match = known.first(where: { fingerprint($0.cursor) == fingerprint(cursor) }) {
            return match.label
        }
        return "other"
    }

    private static var known: [(label: String, cursor: NSCursor)] {
        [("arrow", .arrow), ("iBeam", .iBeam), ("pointingHand", .pointingHand),
         ("resizeUpDown", .resizeUpDown), ("resizeLeftRight", .resizeLeftRight),
         ("resizeUp", .resizeUp), ("resizeDown", .resizeDown),
         ("resizeLeft", .resizeLeft), ("resizeRight", .resizeRight),
         ("openHand", .openHand), ("closedHand", .closedHand),
         ("crosshair", .crosshair), ("operationNotAllowed", .operationNotAllowed)]
    }

}
