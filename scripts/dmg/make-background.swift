// Draws the Parrot DMG background. Usage: swift make-background.swift <out-prefix>
// Writes <prefix>.png (1x) and <prefix>@2x.png. Canvas is 660x400 pt.
import AppKit

let W = 660.0, H = 400.0
let brand = NSColor(srgbRed: 0.93, green: 0.30, blue: 0.20, alpha: 1)
let brandDark = NSColor(srgbRed: 0.80, green: 0.20, blue: 0.14, alpha: 1)
let canvas = NSColor(srgbRed: 0.985, green: 0.965, blue: 0.94, alpha: 1)
let grey = NSColor(srgbRed: 0.45, green: 0.43, blue: 0.41, alpha: 1)

func render(scale: Int, to outPath: String) {
    let s = CGFloat(scale)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(W) * scale, pixelsHigh: Int(H) * scale,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: W, height: H)   // points; DPI follows scale
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    _ = s
    canvas.setFill(); NSRect(x: 0, y: 0, width: W, height: H).fill()

    // Header band (AppKit origin is bottom-left)
    let hh = 104.0
    let band = NSRect(x: 0, y: H - hh, width: W, height: hh)
    NSGradient(starting: brand, ending: brandDark)!.draw(in: band, angle: -90)
    let shadow = NSGradient(starting: NSColor(white: 0, alpha: 0.10), ending: NSColor(white: 0, alpha: 0))!
    shadow.draw(in: NSRect(x: 0, y: H - hh - 8, width: W, height: 8), angle: -90)

    func draw(_ str: String, font: NSFont, color: NSColor, kern: CGFloat = 0, centerY: CGFloat, x: CGFloat? = nil) {
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .kern: kern]
        let a = NSAttributedString(string: str, attributes: attrs)
        let sz = a.size()
        a.draw(at: NSPoint(x: x ?? (W - sz.width + kern) / 2, y: centerY - sz.height / 2))
    }
    draw("Parrot", font: .systemFont(ofSize: 44, weight: .heavy), color: .white, kern: -0.5, centerY: H - 44)
    draw("Your iPhone, anywhere.", font: .systemFont(ofSize: 15, weight: .medium),
         color: NSColor(white: 1, alpha: 0.88), kern: 0.4, centerY: H - 80)

    // Arrow between icon slots (icon centres at x=175 and x=485, y=230 from top)
    let cy = H - 222.0
    brand.setStroke(); brand.setFill()
    let path = NSBezierPath()
    path.lineWidth = 4; path.lineCapStyle = .round
    path.move(to: NSPoint(x: 252, y: cy - 6))
    path.curve(to: NSPoint(x: 400, y: cy - 6), controlPoint1: NSPoint(x: 295, y: cy + 38), controlPoint2: NSPoint(x: 357, y: cy + 38))
    var dash: [CGFloat] = [0.1, 11]; path.setLineDash(&dash, count: 2, phase: 0)
    path.stroke()
    let head = NSBezierPath()
    head.lineWidth = 5; head.lineCapStyle = .round; head.lineJoinStyle = .round
    let tip = NSPoint(x: 404, y: cy - 10), ang = atan2(-44.0, 43.0), L = 16.0, spread = 0.5
    head.move(to: NSPoint(x: tip.x - L * cos(ang - spread), y: tip.y - L * sin(ang - spread)))
    head.line(to: tip)
    head.line(to: NSPoint(x: tip.x - L * cos(ang + spread), y: tip.y - L * sin(ang + spread)))
    head.stroke()

    // Footer (kept below icon labels, which end ~y=320 from top)
    let f = NSFont.systemFont(ofSize: 11, weight: .semibold)
    draw("DRAG PARROT INTO APPLICATIONS", font: f, color: grey, kern: 2.4, centerY: 62)
    draw("First open: System Settings \u{2192} Privacy & Security \u{2192} Open Anyway",
         font: .systemFont(ofSize: 11, weight: .regular), color: grey.withAlphaComponent(0.8), kern: 0.2, centerY: 40)

    NSGraphicsContext.restoreGraphicsState()
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: outPath))
}
let p = CommandLine.arguments[1]
render(scale: 1, to: p + ".png")
render(scale: 2, to: p + "@2x.png")
