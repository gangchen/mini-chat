import AppKit

let pixels = 1024
let phone = CommandLine.arguments.dropFirst(2).contains("--ios")
let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
                              samplesPerPixel: phone ? 3 : 4, hasAlpha: !phone, isPlanar: false, colorSpaceName: .deviceRGB,
                              bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)

let base = NSRect(x: 92, y: 86, width: 840, height: 840)
let shape = phone
    ? NSBezierPath(rect: NSRect(x: 0, y: 0, width: pixels, height: pixels))
    : NSBezierPath(roundedRect: base, xRadius: 189, yRadius: 189)
NSGradient(starting: NSColor(srgbRed: 0.105, green: 0.19, blue: 0.30, alpha: 1),
           ending: NSColor(srgbRed: 0.055, green: 0.085, blue: 0.165, alpha: 1))!.draw(in: shape, angle: 270)
if !phone {
    NSColor.white.withAlphaComponent(0.15).setStroke()
    shape.lineWidth = 4
    shape.stroke()
}

let window = NSBezierPath(roundedRect: NSRect(x: 250, y: 280, width: 524, height: 414),
                          xRadius: 64, yRadius: 64)
NSColor(srgbRed: 0.71, green: 0.87, blue: 1, alpha: 0.14).setFill()
window.fill()
NSColor(srgbRed: 0.62, green: 0.82, blue: 1, alpha: 0.68).setStroke()
window.lineWidth = 17
window.stroke()

let divider = NSBezierPath()
divider.move(to: NSPoint(x: 259, y: 591))
divider.line(to: NSPoint(x: 765, y: 591))
divider.lineWidth = 14
divider.stroke()

for i in 0..<3 {
    NSColor(srgbRed: 0.62, green: 0.82, blue: 1, alpha: 0.72).setFill()
    NSBezierPath(ovalIn: NSRect(x: 312 + i * 36, y: 624, width: 15, height: 15)).fill()
}

let command = NSBezierPath()
command.move(to: NSPoint(x: 380, y: 507))
command.line(to: NSPoint(x: 465, y: 434))
command.line(to: NSPoint(x: 380, y: 361))
command.move(to: NSPoint(x: 517, y: 361))
command.line(to: NSPoint(x: 640, y: 361))
command.lineCapStyle = .round
command.lineJoinStyle = .round
command.lineWidth = 27
NSColor(srgbRed: 0.35, green: 0.94, blue: 0.79, alpha: 1).setStroke()
command.stroke()

NSGraphicsContext.restoreGraphicsState()
let png = bitmap.representation(using: .png, properties: [:])!
try png.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
