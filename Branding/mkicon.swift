import AppKit
// Usage: mkicon <square-src.png> <out-1024.png>
// Apple macOS icon grid: 824pt rounded rect (corner ~185) centred on a 1024 canvas.
let a = CommandLine.arguments
guard let src = NSImage(contentsOfFile: a[1]) else { fatalError("cannot read") }
let size = 1024, inset: CGFloat = 100, body: CGFloat = 824, radius: CGFloat = 185
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8,
    samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
let rect = NSRect(x: inset, y: inset, width: body, height: body)
let shadow = NSShadow(); shadow.shadowColor = NSColor.black.withAlphaComponent(0.25)
shadow.shadowOffset = NSSize(width: 0, height: -10); shadow.shadowBlurRadius = 20
NSGraphicsContext.current!.saveGraphicsState(); shadow.set()
NSColor.black.setFill(); NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
NSGraphicsContext.current!.restoreGraphicsState()
NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).addClip()
src.draw(in: rect)
NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: a[2]))
