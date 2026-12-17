import AppKit

// The icon and the menu bar template share a single 512-point drawing.
let destination = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)

func color(_ hex: Int, _ alpha: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat(hex >> 16) / 255, green: CGFloat((hex >> 8) & 255) / 255,
            blue: CGFloat(hex & 255) / 255, alpha: alpha)
}

func gradient(_ path: NSBezierPath, _ colors: [Int], _ angle: CGFloat) {
    NSGradient(colors: colors.map { color($0) })!.draw(in: path, angle: angle)
}

func drawTile() {
    // Continuous corners with a quiet rim against dark wallpapers.
    let tile = NSBezierPath()
    tile.move(to: .init(x: 256, y: 50))
    for _ in 0..<4 {
        tile.line(to: .init(x: 317, y: 50))
        tile.curve(to: .init(x: 462, y: 195), controlPoint1: .init(x: 423, y: 50),
                   controlPoint2: .init(x: 462, y: 89))
        tile.line(to: .init(x: 462, y: 256))
        tile.transform(using: AffineTransform(m11: 0, m12: -1, m21: 1, m22: 0, tX: 0, tY: 512))
    }
    tile.close()
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = color(0x081834, 0.24)
    shadow.shadowOffset = .init(width: 0, height: -6)
    shadow.shadowBlurRadius = 10
    shadow.set()
    color(0x2037ad).setFill()
    tile.fill()
    NSGraphicsContext.restoreGraphicsState()
    gradient(tile, [0x28cde3, 0x216df1, 0x4534cc, 0x24106d], -64)
    tile.lineWidth = 2
    color(0xffffff, 0.28).setStroke()
    tile.stroke()
}

// Three tapered currents. The two light faces remain separate in the menu template.
func drawWisp(template: Bool, small: Bool) {
    let tail = NSBezierPath()
    tail.move(to: .init(x: 93, y: small ? 290 : 266))
    tail.curve(to: .init(x: 195, y: 202), controlPoint1: .init(x: 117, y: 197), controlPoint2: .init(x: 151, y: 186))
    tail.curve(to: .init(x: 263, y: 333), controlPoint1: .init(x: 246, y: 222), controlPoint2: .init(x: 226, y: 278))
    tail.curve(to: .init(x: 193, y: 156), controlPoint1: .init(x: 262, y: 235), controlPoint2: .init(x: 254, y: 156))
    tail.curve(to: .init(x: 93, y: small ? 290 : 266), controlPoint1: .init(x: 135, y: 156), controlPoint2: .init(x: 104, y: 190))
    tail.close()

    let crest = NSBezierPath()
    crest.move(to: .init(x: 141, y: 169))
    crest.curve(to: .init(x: 215, y: 304), controlPoint1: .init(x: 204, y: 165), controlPoint2: .init(x: 196, y: 251))
    crest.curve(to: .init(x: 356, y: 404), controlPoint1: .init(x: 238, y: 366), controlPoint2: .init(x: 289, y: 405))
    crest.curve(to: .init(x: 282, y: 269), controlPoint1: .init(x: 304, y: 379), controlPoint2: .init(x: 298, y: 331))
    crest.curve(to: .init(x: 141, y: 169), controlPoint1: .init(x: 265, y: 202), controlPoint2: .init(x: 220, y: 92))
    crest.close()

    let curl = NSBezierPath()
    curl.move(to: .init(x: small ? 262 : 241, y: 158))
    curl.curve(to: .init(x: 320, y: 255), controlPoint1: .init(x: small ? 301 : 286, y: 155), controlPoint2: .init(x: 298, y: 217))
    curl.curve(to: .init(x: 424, y: 317), controlPoint1: .init(x: 342, y: 295), controlPoint2: .init(x: 378, y: 319))
    curl.curve(to: .init(x: 367, y: 219), controlPoint1: .init(x: 389, y: 293), controlPoint2: .init(x: 385, y: 254))
    curl.curve(to: .init(x: small ? 262 : 241, y: 158), controlPoint1: .init(x: 334, y: 153), controlPoint2: .init(x: 292, y: 119))
    curl.close()

    if template {
        NSColor.black.setFill()
        tail.fill()
        crest.fill()
        curl.fill()
    } else {
        gradient(tail, [0x1764da, 0x9ef9ff, 0xffffff], 125)
        gradient(crest, [0x78ecff, 0xfaffff, 0xffffff], 52)
        gradient(curl, [0x8395ff, 0xc0faff, 0xffffff], 48)
    }
}

func render(points: Int, scale: Int, template: Bool = false) throws {
    let pixels = points * scale
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let transform = NSAffineTransform()
    transform.scale(by: CGFloat(pixels) / (template ? 344 : 512))
    if template { transform.translateX(by: -84, yBy: -96) }
    transform.concat()
    if !template { drawTile() }
    drawWisp(template: template, small: pixels <= 40)
    NSGraphicsContext.restoreGraphicsState()
    let base = template ? "WispTemplate" : "icon_\(points)x\(points)"
    let folder = template ? destination.deletingLastPathComponent() : destination
    let name = base + (scale == 2 ? "@2x" : "") + ".png"
    try rep.representation(using: .png, properties: [:])!.write(to: folder.appendingPathComponent(name))
}

for scale in [1, 2] {
    for points in [16, 32, 128, 256, 512] { try render(points: points, scale: scale) }
    try render(points: 18, scale: scale, template: true)
}
