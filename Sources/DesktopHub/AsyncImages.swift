import SwiftUI
import ImageIO

final class ImageLoader: @unchecked Sendable {
    static let shared = ImageLoader()
    let icons = NSCache<NSURL, NSImage>()
    let thumbnails = NSCache<NSURL, NSImage>()
    /// 64 px rasters for list rows. A card draws the icon at 17–32 pt, and handing SwiftUI
    /// the 192 px raster made every row-mount pay to downscale it again.
    let smallIcons = NSCache<NSURL, NSImage>()
    let queue = DispatchQueue(label: "dev.local.DesktopHub.images", qos: .userInitiated)
    init() {
        icons.countLimit = 256; icons.totalCostLimit = 32 * 1024 * 1024
        thumbnails.totalCostLimit = 8 * 1024 * 1024
        smallIcons.countLimit = 256; smallIcons.totalCostLimit = 4 * 1024 * 1024
    }
    func cached(_ url: URL?, thumbnail: Bool) -> NSImage? {
        guard let url else { return nil }; return (thumbnail ? thumbnails : icons).object(forKey: url as NSURL)
    }
    func cachedSmallIcon(_ url: URL?) -> NSImage? {
        guard let url else { return nil }; return smallIcons.object(forKey: url as NSURL)
    }
    func loadSmallIcon(_ url: URL) async -> NSImage? {
        if let image = smallIcons.object(forKey: url as NSURL) { return image }
        return await withCheckedContinuation { continuation in
            queue.async {
                if let image = self.smallIcons.object(forKey: url as NSURL) {
                    continuation.resume(returning: image); return
                }
                guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 64,
                                                 bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                                 isPlanar: false, colorSpaceName: .deviceRGB,
                                                 bytesPerRow: 0, bitsPerPixel: 0),
                      let context = NSGraphicsContext(bitmapImageRep: rep) else {
                    continuation.resume(returning: nil); return
                }
                NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = context
                NSWorkspace.shared.icon(forFile: url.path).draw(in: NSRect(x: 0, y: 0, width: 64, height: 64))
                NSGraphicsContext.restoreGraphicsState()
                let image = rep.cgImage.map { NSImage(cgImage: $0, size: NSSize(width: 32, height: 32)) }
                if let image { self.smallIcons.setObject(image, forKey: url as NSURL, cost: 64 * 64 * 4) }
                continuation.resume(returning: image)
            }
        }
    }
    func prewarm(_ urls: [URL]) {
        Task.detached(priority: .utility) { for url in urls { _ = await self.load(url, thumbnail: false) } }
    }
    func load(_ url: URL, thumbnail: Bool) async -> NSImage? {
        let cache = thumbnail ? thumbnails : icons
        if let image = cache.object(forKey: url as NSURL) { return image }
        return await withCheckedContinuation { continuation in
            queue.async {
                let cache = thumbnail ? self.thumbnails : self.icons
                // Concurrent folder previews and adjacent pages may request the same icon.
                // Check again on the serial worker before repeating Launch Services I/O.
                if let image = cache.object(forKey: url as NSURL) { continuation.resume(returning: image); return }
                let image: NSImage?
                if thumbnail {
                    let options = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 160, kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary
                    image = CGImageSourceCreateWithURL(url as CFURL, nil).flatMap { CGImageSourceCreateThumbnailAtIndex($0, 0, options) }.map { NSImage(cgImage: $0, size: .zero) }
                } else {
                    let original = NSWorkspace.shared.icon(forFile: url.path)
                    // Decode pixels on the worker, not during the first animation frame.
                    if let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 192, pixelsHigh: 192, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0), let context = NSGraphicsContext(bitmapImageRep: rep) {
                        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = context
                        original.draw(in: NSRect(x: 0, y: 0, width: 192, height: 192)); NSGraphicsContext.restoreGraphicsState()
                        image = rep.cgImage.map { NSImage(cgImage: $0, size: NSSize(width: 192, height: 192)) }
                    } else { image = original }
                }
                if let image { cache.setObject(image, forKey: url as NSURL, cost: thumbnail ? 160 * 160 * 4 : 192 * 192 * 4) }
                continuation.resume(returning: image)
            }
        }
    }
}

struct AsyncFileImage: View {
    let url: URL?
    var thumbnail = false
    var smallIcon = false
    @State private var image: NSImage?
    var body: some View {
        Group {
            if let image = image ?? (smallIcon ? ImageLoader.shared.cachedSmallIcon(url)
                                               : ImageLoader.shared.cached(url, thumbnail: thumbnail)) {
                Image(nsImage: image).resizable().scaledToFit()
            }
            else { Image(systemName: thumbnail ? "photo" : "app.dashed").resizable().scaledToFit().foregroundStyle(.secondary) }
        }.task(id: url) {
            guard let url else { image = nil; return }
            let result = smallIcon ? await ImageLoader.shared.loadSmallIcon(url)
                                   : await ImageLoader.shared.load(url, thumbnail: thumbnail)
            if !Task.isCancelled { image = result }
        }
    }
}
