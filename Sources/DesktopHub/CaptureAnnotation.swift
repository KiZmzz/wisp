import AppKit
import CoreGraphics
import HubCore

enum AnnotationTool: String, CaseIterable, Identifiable {
    case select, rectangle, ellipse, arrow, pen, text, tag, mosaic, redact, crop
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .select: return "cursorarrow"
        case .rectangle: return "rectangle"
        case .ellipse: return "circle"
        case .arrow: return "arrow.up.right"
        case .pen: return "pencil.tip"
        case .text: return "textformat"
        case .tag: return "tag"
        case .mosaic: return "square.grid.3x3.fill"
        case .redact: return "rectangle.fill"
        case .crop: return "crop"
        }
    }
    var isDrawing: Bool { ![.select, .text, .tag].contains(self) }
    /// The overlay has no dedicated pointer tool: a blank click returns to
    /// navigation, while clicking a mark edits it with the active tool intact.
    static let overlayTools: [AnnotationTool] = [.rectangle, .ellipse, .arrow, .pen, .text, .tag, .mosaic, .redact]
    static let editorTools: [AnnotationTool] = [.select, .rectangle, .ellipse, .arrow, .pen, .text, .tag, .mosaic, .redact, .crop]
    var hasFill: Bool { self == .rectangle || self == .ellipse }
    var hasTextStyle: Bool { self == .text || self == .tag }
    var hasStroke: Bool { ![.text, .tag, .mosaic, .redact, .crop].contains(self) }

    @MainActor func localizedTitle(in state: HubState) -> String {
        switch self {
        case .select: return state.text("选择/移动对象", "Select/move object")
        case .rectangle, .ellipse: return state.text("形状", "Shape")
        case .arrow: return state.text("箭头", "Arrow")
        case .pen: return state.text("画笔", "Brush")
        case .text: return state.text("文字", "Text")
        case .tag: return state.text("标签", "Label")
        case .mosaic: return state.text("马赛克", "Mosaic")
        case .redact: return state.text("遮挡", "Redact")
        case .crop: return state.text("裁剪", "Crop")
        }
    }
}

enum AnnotationFill: String, CaseIterable, Identifiable {
    case outline, filled
    var id: String { rawValue }
}

enum MosaicEffect: String, CaseIterable, Identifiable {
    case pixelate, blur
    var id: String { rawValue }
}

/// QQ-style mosaic: box-select a rectangle, or paint along a stroke.
enum MosaicStyle: String, CaseIterable, Identifiable {
    case region, brush
    var id: String { rawValue }
}

enum MosaicStrength: Int, CaseIterable, Identifiable {
    case fine = 0, medium = 1, coarse = 2
    var id: Int { rawValue }
    var factor: CGFloat {
        switch self {
        case .fine: return 1.0 / 7.0
        case .medium: return 1.0 / 12.0
        case .coarse: return 1.0 / 20.0
        }
    }
}

enum AnnotationFonts {
    static let names: [String] = ["", "PingFang SC", "Helvetica Neue", "Menlo"]
    static func font(_ name: String, size: CGFloat, weight: NSFont.Weight = .medium) -> NSFont {
        guard !name.isEmpty, let named = NSFont(name: name, size: size) else {
            return .systemFont(ofSize: size, weight: weight)
        }
        return named
    }
    static func label(_ name: String, english: Bool) -> String {
        switch name {
        case "PingFang SC": return "苹方"
        case "Helvetica Neue": return "Helvetica"
        case "Menlo": return "Menlo"
        default: return english ? "System" : "系统"
        }
    }
}

enum AnnotationPalette {
    static let accent = NSColor(srgbRed: 0.18, green: 0.72, blue: 0.36, alpha: 1)
    static let colors: [NSColor] = [
        NSColor(srgbRed: 0.96, green: 0.23, blue: 0.24, alpha: 1),
        NSColor(srgbRed: 1.00, green: 0.58, blue: 0.12, alpha: 1),
        NSColor(srgbRed: 0.98, green: 0.82, blue: 0.18, alpha: 1),
        NSColor(srgbRed: 0.24, green: 0.78, blue: 0.38, alpha: 1),
        NSColor(srgbRed: 0.20, green: 0.55, blue: 0.96, alpha: 1),
        NSColor(srgbRed: 0.66, green: 0.32, blue: 0.92, alpha: 1),
        NSColor.white,
        NSColor.black
    ]
    static let widths: [CGFloat] = [3, 6, 9]
    static let fontSizes: [CGFloat] = [12, 16, 24, 32]
}

struct Mark: @unchecked Sendable {
    let id: UUID
    var tool: AnnotationTool
    var start: CGPoint
    var end: CGPoint
    var points: [CGPoint]
    var color: NSColor
    var text: String
    var width: CGFloat
    var fontSize: CGFloat
    var tagNumber: Int?
    var fill: AnnotationFill = .outline
    var fontName: String = ""
    var mosaicEffect: MosaicEffect = .pixelate
    var mosaicStrength: MosaicStrength = .medium
    var mosaicStyle: MosaicStyle = .region

    init(id: UUID = UUID(), tool: AnnotationTool, start: CGPoint, end: CGPoint, points: [CGPoint] = [],
         color: NSColor, text: String = "", width: CGFloat = 6, fontSize: CGFloat = 16, tagNumber: Int? = nil,
         fill: AnnotationFill = .outline, fontName: String = "", mosaicEffect: MosaicEffect = .pixelate,
         mosaicStrength: MosaicStrength = .medium, mosaicStyle: MosaicStyle = .region) {
        self.id = id; self.tool = tool; self.start = start; self.end = end; self.points = points
        self.color = color; self.text = text; self.width = width; self.fontSize = fontSize; self.tagNumber = tagNumber
        self.fill = fill; self.fontName = fontName; self.mosaicEffect = mosaicEffect; self.mosaicStrength = mosaicStrength
        self.mosaicStyle = mosaicStyle
    }

    var rect: CGRect {
        CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
               width: abs(end.x - start.x), height: abs(end.y - start.y))
    }

    var textRect: CGRect {
        let size = textSize
        return CGRect(x: start.x, y: start.y - size.height, width: size.width, height: size.height)
    }

    var textSize: CGSize {
        guard !text.isEmpty else { return CGSize(width: max(8, fontSize), height: fontSize) }
        let attributes: [NSAttributedString.Key: Any] = [.font: AnnotationFonts.font(fontName, size: fontSize)]
        let measured = (text as NSString).boundingRect(with: CGSize(width: 640, height: CGFloat.greatestFiniteMagnitude),
                                                        options: [.usesLineFragmentOrigin, .usesFontLeading],
                                                        attributes: attributes)
        return CGSize(width: ceil(measured.width) + 2, height: ceil(measured.height) + 2)
    }

    private var strokeBounds: CGRect {
        var box = rect
        for point in points {
            box = box.union(CGRect(x: point.x, y: point.y, width: 0, height: 0))
        }
        return box.insetBy(dx: -width / 2, dy: -width / 2)
    }

    private func hitsStroke(_ point: CGPoint, tolerance: CGFloat) -> Bool {
        let nodes = points.isEmpty ? [start, end] : [start] + points + [end]
        let limit = max(8, width / 2 + tolerance)
        guard nodes.count > 1 else { return nodes.first.map { $0.distance(to: point) <= limit } ?? false }
        for index in 1..<nodes.count where Self.distance(point, toSegment: nodes[index - 1], nodes[index]) <= limit {
            return true
        }
        return false
    }

    var bounds: CGRect {
        switch tool {
        case .pen:
            return strokeBounds
        case .mosaic where mosaicStyle == .brush:
            return strokeBounds
        case .text:
            return textRect
        case .tag:
            let radius = max(10, width * 1.8)
            var box = CGRect(x: start.x - radius, y: start.y - radius, width: radius * 2, height: radius * 2)
            if !text.isEmpty {
                let size = tagNoteSize
                box = box.union(CGRect(x: start.x + radius + 4, y: start.y - size.height / 2, width: size.width, height: size.height))
            }
            return box
        default:
            return rect
        }
    }

    var tagNoteSize: CGSize {
        guard !text.isEmpty else { return .zero }
        let attributes: [NSAttributedString.Key: Any] = [.font: AnnotationFonts.font(fontName, size: max(11, fontSize * 0.8))]
        let measured = (text as NSString).size(withAttributes: attributes)
        return CGSize(width: ceil(measured.width) + 12, height: ceil(measured.height) + 6)
    }

    func contains(_ point: CGPoint, tolerance: CGFloat = 6) -> Bool {
        switch tool {
        case .select:
            return false
        case .rectangle, .ellipse, .redact, .crop:
            return bounds.insetBy(dx: -tolerance, dy: -tolerance).contains(point)
        case .mosaic:
            if mosaicStyle == .brush { return hitsStroke(point, tolerance: tolerance) }
            return bounds.insetBy(dx: -tolerance, dy: -tolerance).contains(point)
        case .arrow:
            return Self.distance(point, toSegment: start, end) <= max(8, width / 2 + tolerance)
        case .pen:
            return hitsStroke(point, tolerance: tolerance)
        case .text:
            return textRect.insetBy(dx: -tolerance, dy: -tolerance).contains(point)
        case .tag:
            return bounds.insetBy(dx: -tolerance, dy: -tolerance).contains(point)
        }
    }

    mutating func move(by delta: CGSize) {
        start.x += delta.width; start.y += delta.height
        end.x += delta.width; end.y += delta.height
        points = points.map { CGPoint(x: $0.x + delta.width, y: $0.y + delta.height) }
    }

    mutating func scale(from old: CGRect, to new: CGRect) {
        func map(_ point: CGPoint) -> CGPoint {
            CGPoint(x: new.minX + (point.x - old.minX) * new.width / max(1, old.width),
                    y: new.minY + (point.y - old.minY) * new.height / max(1, old.height))
        }
        start = map(start); end = map(end); points = points.map(map)
        let factor = min(new.width / max(1, old.width), new.height / max(1, old.height))
        width = max(1, width * factor)
        fontSize = max(9, fontSize * factor)
    }

    private static func distance(_ point: CGPoint, toSegment a: CGPoint, _ b: CGPoint) -> CGFloat {
        let dx = b.x - a.x, dy = b.y - a.y
        let lengthSquared = dx * dx + dy * dy
        guard lengthSquared > 0.0001 else { return point.distance(to: a) }
        let t = max(0, min(1, ((point.x - a.x) * dx + (point.y - a.y) * dy) / lengthSquared))
        return point.distance(to: CGPoint(x: a.x + t * dx, y: a.y + t * dy))
    }
}

private extension CGPoint {
    func distance(to other: CGPoint) -> CGFloat { hypot(x - other.x, y - other.y) }
}

/// A pre-shrunk copy of the frozen image used to tile a mosaic without doing a
/// per-pixel blur while the pointer moves. The image is stored at 1/12 of the
/// display size; drawing its source rect back at full size with interpolation
/// off produces the block pattern.
struct MosaicSource: @unchecked Sendable {
    let image: NSImage
    let unitScale: CGFloat
}

/// Holds the mosaic copies while they are built on a background queue.
///
/// Downscaling a 4K screenshot three times is real work (tens of milliseconds).
/// Doing it before the overlay appears delayed the first frame for a feature the
/// user may never touch, so the copies are produced alongside the presentation
/// and the canvas draws a flat block until they land.
final class MosaicSlot: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: MosaicBank?
    var bank: MosaicBank? {
        lock.lock(); defer { lock.unlock() }
        return stored
    }
    func store(_ next: MosaicBank?) {
        lock.lock(); stored = next; lock.unlock()
    }
}

/// Three pre-shrunk copies of the frozen screen. Pixelate draws them with
/// nearest-neighbour sampling; blur uses smooth interpolation on the same
/// cached copy, so neither effect pays for a per-frame filter.
struct MosaicBank: @unchecked Sendable {
    let sources: [MosaicStrength: MosaicSource]

    func source(for strength: MosaicStrength) -> MosaicSource? { sources[strength] ?? sources[.medium] }

    static func make(from source: CGImage, displaySize: CGSize) -> MosaicBank? {
        var built: [MosaicStrength: MosaicSource] = [:]
        for strength in MosaicStrength.allCases {
            let factor = strength.factor
            let width = max(2, Int(displaySize.width * factor * 2))
            let height = max(2, Int(displaySize.height * factor * 2))
            guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { continue }
            context.interpolationQuality = .low
            context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
            guard let scaled = context.makeImage() else { continue }
            built[strength] = MosaicSource(image: NSImage(cgImage: scaled, size: CGSize(width: CGFloat(width) / 2, height: CGFloat(height) / 2)),
                                           unitScale: factor)
        }
        return built.isEmpty ? nil : MosaicBank(sources: built)
    }

    static func make(from source: CGImage) -> MosaicBank? {
        make(from: source, displaySize: CGSize(width: source.width, height: source.height))
    }
}

enum AnnotationDrawing {
    static func draw(_ mark: Mark, mosaic: MosaicBank?) {
        guard mark.tool != .select else { return }
        mark.color.setStroke(); mark.color.setFill()
        switch mark.tool {
        case .select:
            break
        case .arrow:
            let path = NSBezierPath(); path.lineWidth = mark.width; path.lineCapStyle = .round; path.lineJoinStyle = .round
            path.move(to: mark.start); path.line(to: mark.end)
            let angle = atan2(mark.end.y - mark.start.y, mark.end.x - mark.start.x)
            let length = max(16, mark.width * 3.4)
            for offset in [-0.55, 0.55] {
                path.move(to: mark.end)
                path.line(to: CGPoint(x: mark.end.x - cos(angle + offset) * length, y: mark.end.y - sin(angle + offset) * length))
            }
            path.stroke()
        case .rectangle:
            let path = NSBezierPath(roundedRect: mark.rect, xRadius: 3, yRadius: 3)
            if mark.fill == .filled { mark.color.setFill(); path.fill() }
            path.lineWidth = mark.width; path.stroke()
        case .ellipse:
            let path = NSBezierPath(ovalIn: mark.rect)
            if mark.fill == .filled { mark.color.setFill(); path.fill() }
            path.lineWidth = mark.width; path.stroke()
        case .pen:
            let path = strokePath(mark); path.stroke()
        case .mosaic:
            drawMosaic(mark, bank: mosaic)
        case .redact:
            mark.color.setFill(); mark.rect.fill()
        case .text:
            drawText(mark)
        case .tag:
            drawTag(mark)
        case .crop:
            mark.color.setStroke()
            let path = NSBezierPath(rect: mark.rect); path.lineWidth = 1; path.stroke()
        }
    }

    static func drawSelection(_ mark: Mark, accent: NSColor = .systemBlue) {
        accent.setStroke()
        let path = NSBezierPath(rect: mark.bounds.insetBy(dx: -4, dy: -4))
        path.lineWidth = 1
        path.setLineDash([4, 3], count: 2, phase: 0)
        path.stroke()
        for handle in OverlayHandle.allCases {
            let rect = handleRect(handle, in: mark.bounds.insetBy(dx: -4, dy: -4))
            accent.withAlphaComponent(0.9).setFill()
            NSBezierPath(ovalIn: rect).fill()
            NSColor.white.setStroke()
            let outline = NSBezierPath(ovalIn: rect); outline.lineWidth = 1; outline.stroke()
        }
    }

    static func handleRect(_ handle: OverlayHandle, in bounds: CGRect) -> CGRect {
        let side: CGFloat = 7
        let x: CGFloat
        let y: CGFloat
        switch handle {
        case .topLeft: x = bounds.minX; y = bounds.maxY
        case .top: x = bounds.midX; y = bounds.maxY
        case .topRight: x = bounds.maxX; y = bounds.maxY
        case .right: x = bounds.maxX; y = bounds.midY
        case .bottomRight: x = bounds.maxX; y = bounds.minY
        case .bottom: x = bounds.midX; y = bounds.minY
        case .bottomLeft: x = bounds.minX; y = bounds.minY
        case .left: x = bounds.minX; y = bounds.midY
        }
        return CGRect(x: x - side / 2, y: y - side / 2, width: side, height: side)
    }

    static func drawMosaic(_ mark: Mark, bank: MosaicBank?) {
        let region = mark.mosaicStyle != .brush
        let rect = region ? mark.rect : mark.bounds
        guard rect.width > 1, rect.height > 1 else { return }
        guard let source = bank?.source(for: mark.mosaicStrength) else {
            NSColor.black.withAlphaComponent(0.85).setFill()
            if region {
                NSBezierPath(rect: rect).fill()
            } else {
                let path = strokePath(mark)
                path.lineWidth = max(1, mark.width)
                path.stroke()
            }
            return
        }
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        if region {
            context.clip(to: rect)
        } else {
            context.addPath(strokePath(mark).cgPath)
            context.setLineWidth(max(1, mark.width))
            context.setLineCap(.round)
            context.setLineJoin(.round)
            context.replacePathWithStrokedPath()
            context.clip()
        }
        let scale = source.unitScale
        let from = CGRect(x: rect.minX * scale, y: rect.minY * scale, width: rect.width * scale, height: rect.height * scale)
        let interpolation: NSImageInterpolation = mark.mosaicEffect == .pixelate ? .none : .high
        source.image.draw(in: rect, from: from, operation: .copy, fraction: 1, respectFlipped: false,
                          hints: [.interpolation: interpolation.rawValue])
        context.restoreGState()
    }

    static func drawText(_ mark: Mark) {
        guard !mark.text.isEmpty else { return }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        let attributes: [NSAttributedString.Key: Any] = [
            .font: AnnotationFonts.font(mark.fontName, size: mark.fontSize),
            .foregroundColor: mark.color,
            .paragraphStyle: paragraph
        ]
        (mark.text as NSString).draw(in: mark.textRect, withAttributes: attributes)
    }

    static func drawTag(_ mark: Mark) {
        let radius = max(10, mark.width * 1.8)
        let center = mark.start
        let circle = NSBezierPath(ovalIn: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
        mark.color.setFill(); circle.fill()
        let number = "\(mark.tagNumber ?? 1)"
        let numberAttributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: max(10, radius * 1.15), weight: .bold),
            .foregroundColor: NSColor.white
        ]
        let size = (number as NSString).size(withAttributes: numberAttributes)
        (number as NSString).draw(at: CGPoint(x: center.x - size.width / 2, y: center.y - size.height / 2), withAttributes: numberAttributes)
        guard !mark.text.isEmpty else { return }
        let noteSize = mark.tagNoteSize
        let noteRect = CGRect(x: center.x + radius + 4, y: center.y - noteSize.height / 2, width: noteSize.width, height: noteSize.height)
        let background = NSBezierPath(roundedRect: noteRect, xRadius: 4, yRadius: 4)
        mark.color.withAlphaComponent(0.92).setFill(); background.fill()
        let attributes: [NSAttributedString.Key: Any] = [
            .font: AnnotationFonts.font(mark.fontName, size: max(11, mark.fontSize * 0.8)),
            .foregroundColor: NSColor.white
        ]
        (mark.text as NSString).draw(at: CGPoint(x: noteRect.minX + 6, y: noteRect.minY + 3), withAttributes: attributes)
    }

    static func strokePath(_ mark: Mark) -> NSBezierPath {
        let path = NSBezierPath()
        path.lineWidth = max(1, mark.width)
        path.lineCapStyle = .round; path.lineJoinStyle = .round
        let nodes = mark.points.isEmpty ? [mark.start, mark.end] : [mark.start] + mark.points + [mark.end]
        if let first = nodes.first { path.move(to: first) }
        for point in nodes.dropFirst() { path.line(to: point) }
        return path
    }
}

/// Ordered undo/redo for annotation edits. A snapshot is taken before each
/// mutation; undo pushes the current state onto the redo stack.
struct AnnotationHistory {
    private(set) var undo: [[Mark]] = []
    private(set) var redo: [[Mark]] = []
    private let limit = 60

    mutating func record(_ marks: [Mark]) {
        undo.append(marks); if undo.count > limit { undo.removeFirst() }
        redo.removeAll()
    }
    mutating func undo(current: [Mark]) -> [Mark]? {
        guard let previous = undo.popLast() else { return nil }
        redo.append(current); if redo.count > limit { redo.removeFirst() }
        return previous
    }
    mutating func redo(current: [Mark]) -> [Mark]? {
        guard let next = redo.popLast() else { return nil }
        undo.append(current); if undo.count > limit { undo.removeFirst() }
        return next
    }
    var canUndo: Bool { !undo.isEmpty }
    var canRedo: Bool { !redo.isEmpty }
    mutating func reset() { undo.removeAll(); redo.removeAll() }
}
