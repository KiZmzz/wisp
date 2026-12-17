import SwiftUI
import ImageIO
import CoreImage

struct LauncherBackdrop: NSViewRepresentable {
    var mode = "blur"
    func makeNSView(context: Context) -> WallpaperSurface { WallpaperSurface() }
    func updateNSView(_ nsView: WallpaperSurface, context: Context) { nsView.setMode(mode) }
}

/// Bounded decoded wallpaper cache. Neither decoding nor CIContext creation happens on reveal.
final class WallpaperCache: @unchecked Sendable {
    static let shared = WallpaperCache()
    private let images = NSCache<NSString, CGImage>()
    private let queue = DispatchQueue(label: "dev.local.DesktopHub.wallpaper", qos: .utility)
    private lazy var context = CIContext(options: [.cacheIntermediates: false])
    init() { images.countLimit = 6; images.totalCostLimit = 24 * 1024 * 1024 }
    private func key(_ url: URL, blurred: Bool) -> NSString { (url.absoluteString + (blurred ? "#blur" : "#original")) as NSString }
    func cached(_ url: URL, blurred: Bool = true) -> CGImage? { images.object(forKey: key(url, blurred: blurred)) }
    @MainActor func prewarm() {
        for screen in NSScreen.screens {
            guard let url = NSWorkspace.shared.desktopImageURL(for: screen) else { continue }
            Task { _ = await self.load(url) }
        }
    }
    func load(_ url: URL, blurred: Bool = true) async -> CGImage? {
        if let image = cached(url, blurred: blurred) { return image }
        return await withCheckedContinuation { continuation in
            queue.async {
                if let image = self.cached(url, blurred: blurred) { continuation.resume(returning: image); return }
                guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                      let original = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: blurred ? 960 : 2048, kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary) else { continuation.resume(returning: nil); return }
                if !blurred { self.images.setObject(original, forKey: self.key(url, blurred: false), cost: original.bytesPerRow * original.height); continuation.resume(returning: original); return }
                let input = CIImage(cgImage: original)
                let blurred = input.clampedToExtent().applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 12]).cropped(to: input.extent)
                let image = self.context.createCGImage(blurred, from: input.extent)
                if let image { self.images.setObject(image, forKey: self.key(url, blurred: true), cost: image.bytesPerRow * image.height) }
                continuation.resume(returning: image)
            }
        }
    }
}

final class WallpaperSurface: NSView {
    private let effect = NSVisualEffectView()
    private var task: Task<Void, Never>?
    private var currentURL: URL?
    private var mode = "blur"
    /// Created only when the glass backdrop is actually chosen. A hidden
    /// `NSGlassEffectView` still brings a full-screen backdrop layer into the window, and
    /// that layer is part of what the first launcher frame has to composite.
    private var glass: NSGlassEffectView?
    override init(frame: NSRect) {
        super.init(frame: frame); wantsLayer = true
        effect.material = .fullScreenUI; effect.blendingMode = .behindWindow; effect.state = .active
        effect.frame = bounds; effect.autoresizingMask = [.width, .height]; addSubview(effect)
    }
    required init?(coder: NSCoder) { nil }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); refreshWallpaper() }
    override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); refreshWallpaper() }
    private func glassView() -> NSGlassEffectView {
        if let glass { return glass }
        let view = NSGlassEffectView()
        view.style = .regular; view.cornerRadius = 0; view.contentView = NSView()
        if #available(macOS 27, *) { view.effectIsInteractive = false }
        view.frame = bounds; view.autoresizingMask = [.width, .height]
        addSubview(view); glass = view
        return view
    }
    func setMode(_ value: String) {
        guard mode != value else { return }; mode = value; currentURL = nil; task?.cancel()
        layer?.contents = nil
        if value == "glass" { glassView().isHidden = false; effect.isHidden = true }
        else { glass?.isHidden = true; effect.isHidden = false; refreshWallpaper() }
    }
    private func refreshWallpaper() {
        guard mode != "glass" else { return }
        let screen = window?.screen ?? NSScreen.main
        guard let screen, let url = NSWorkspace.shared.desktopImageURL(for: screen), url != currentURL else { return }
        currentURL = url; task?.cancel()
        let blurred = mode != "wallpaper"
        if let image = WallpaperCache.shared.cached(url, blurred: blurred) { display(image); return }
        task = Task { @MainActor [weak self] in
            let image = await WallpaperCache.shared.load(url, blurred: blurred)
            guard !Task.isCancelled, let image else { return }; self?.display(image)
        }
    }
    private func display(_ image: CGImage) {
        layer?.contents = image; layer?.contentsGravity = .resizeAspectFill; effect.isHidden = true
    }
    deinit { task?.cancel() }
}
