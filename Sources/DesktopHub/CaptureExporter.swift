import AppKit
import ImageIO
import UniformTypeIdentifiers
import HubCore

/// Encodes and stores captures away from the main thread. The overlay finishes
/// immediately after flattening; PNG/JPEG work and history writes never sit in
/// the selection or annotation path.
@MainActor
final class CaptureExporter {
    let state: HubState
    private let queue = DispatchQueue(label: "dev.local.DesktopHub.capture.encode", qos: .userInitiated)

    init(state: HubState) { self.state = state }

    nonisolated static func encode(_ image: CGImage, format: CaptureImageFormat, quality: Double) -> Data? {
        let rep = NSBitmapImageRep(cgImage: image)
        switch format {
        case .png:
            return rep.representation(using: .png, properties: [:])
        case .jpeg:
            return rep.representation(using: .jpeg, properties: [.compressionFactor: max(0.1, min(1.0, quality))])
        }
    }

    nonisolated static func data(from image: NSImage) -> Data? {
        guard let cg = cgImage(from: image) else { return nil }
        return encode(cg, format: .png, quality: 1)
    }

    nonisolated static func cgImage(from image: NSImage) -> CGImage? {
        if let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) { return cg }
        guard let data = image.tiffRepresentation, let rep = NSBitmapImageRep(data: data) else { return nil }
        return rep.cgImage
    }

    func copy(_ image: NSImage, completion: ((Bool) -> Void)? = nil) {
        guard let cg = Self.cgImage(from: image) else { state.report(HubFailure.message(state.text("无法读取图像数据。", "Could not read the image data."))); completion?(false); return }
        queue.async {
            let data = Self.encode(cg, format: .png, quality: 1)
            Task { @MainActor in
                guard let data else {
                    self.state.report(HubFailure.message(self.state.text("无法生成剪贴板图像。", "Could not encode the clipboard image.")))
                    completion?(false); return
                }
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                pasteboard.setData(data, forType: .png)
                completion?(true)
            }
        }
    }

    /// Finish action: clipboard first, then the local history copy. Both use one
    /// encode so a 4K capture is not compressed twice.
    func copyAndStore(_ image: NSImage, completion: ((URL?) -> Void)? = nil) {
        guard let cg = Self.cgImage(from: image) else {
            state.report(HubFailure.message(state.text("无法读取图像数据。", "Could not read the image data."))); completion?(nil); return
        }
        let format = state.preferences.captureFormat
        let quality = state.preferences.captureJPEGQuality
        let directory = state.directory.appendingPathComponent("Captures")
        let filename = "\(CaptureService.stamp())-\(UUID().uuidString.prefix(6)).\(format == .png ? "png" : "jpg")"
        let url = directory.appendingPathComponent(filename)
        let storeHistory = state.preferences.captureSaveHistory
        queue.async {
            let data = Self.encode(cg, format: .png, quality: 1)
            var historyURL: URL?
            if storeHistory {
                try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let historyData = format == .png ? data : Self.encode(cg, format: format, quality: quality)
                if let historyData, (try? historyData.write(to: url, options: .atomic)) != nil { historyURL = url }
            }
            Task { @MainActor in
                if let data {
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents(); pasteboard.setData(data, forType: .png)
                }
                if historyURL != nil { self.state.loadCaptureHistory() }
                completion?(historyURL)
            }
        }
    }

    func store(_ image: NSImage, completion: ((URL?) -> Void)? = nil) {
        guard state.preferences.captureSaveHistory, let cg = Self.cgImage(from: image) else { completion?(nil); return }
        let format = state.preferences.captureFormat
        let quality = state.preferences.captureJPEGQuality
        let directory = state.directory.appendingPathComponent("Captures")
        let url = directory.appendingPathComponent("\(CaptureService.stamp())-\(UUID().uuidString.prefix(6)).\(format == .png ? "png" : "jpg")")
        queue.async {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            guard let data = Self.encode(cg, format: format, quality: quality),
                  (try? data.write(to: url, options: .atomic)) != nil else {
                Task { @MainActor in self.state.report(HubFailure.message(self.state.text("保存截图历史失败。", "Could not write the capture history file."))); completion?(nil) }
                return
            }
            Task { @MainActor in self.state.loadCaptureHistory(); completion?(url) }
        }
    }

    func save(_ image: NSImage) {
        guard let cg = Self.cgImage(from: image) else { state.report(HubFailure.message(state.text("无法读取图像数据。", "Could not read the image data."))); return }
        let panel = NSSavePanel()
        let format = state.preferences.captureFormat
        panel.allowedContentTypes = [.png, .jpeg]
        panel.nameFieldStringValue = "Capture-\(CaptureService.stamp()).\(format == .png ? "png" : "jpg")"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let chosen: CaptureImageFormat = url.pathExtension.lowercased() == "jpg" || url.pathExtension.lowercased() == "jpeg" ? .jpeg : .png
        let quality = state.preferences.captureJPEGQuality
        queue.async {
            guard let data = Self.encode(cg, format: chosen, quality: quality) else {
                Task { @MainActor in self.state.report(HubFailure.message(self.state.text("无法编码图像。", "Could not encode the image."))) }
                return
            }
            do { try data.write(to: url, options: .atomic) }
            catch { Task { @MainActor in self.state.report(error) } }
        }
    }

    func share(_ image: NSImage, from view: NSView?) {
        guard let view, let cg = Self.cgImage(from: image) else { return }
        queue.async {
            guard let data = Self.encode(cg, format: .png, quality: 1) else { return }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("DesktopHub-\(UUID().uuidString).png")
            guard (try? data.write(to: url, options: .atomic)) != nil else { return }
            Task { @MainActor in
                let picker = NSSharingServicePicker(items: [url])
                picker.show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
            }
        }
    }
}
