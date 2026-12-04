import AppKit

// Draws the PanMule app icon: a mule head with a download arrow on a macOS-style rounded square.
// Usage: make_icon <output.png> [size]

let args = CommandLine.arguments
let outPath = args.count > 1 ? args[1] : "AppIcon.png"
let size = args.count > 2 ? Int(args[2])! : 1024

let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8,
                           samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                           bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
let ctx = NSGraphicsContext.current!.cgContext
ctx.scaleBy(x: CGFloat(size) / 1024, y: CGFloat(size) / 1024)
ctx.setShouldAntialias(true)

func color(_ hex: UInt32, _ a: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: a)
}

// Background tile (Apple's grid: 824 pt tile centred in 1024).
let tile = NSRect(x: 100, y: 100, width: 824, height: 824)
let tilePath = NSBezierPath(roundedRect: tile, xRadius: 186, yRadius: 186)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 28, color: color(0x000000, 0.28).cgColor)
color(0x3730A3).setFill()
tilePath.fill()
ctx.restoreGState()
ctx.saveGState()
tilePath.addClip()
NSGradient(colors: [color(0x6366F1), color(0x4338CA), color(0x0F766E)], atLocations: [0, 0.55, 1],
           colorSpace: .sRGB)!.draw(in: tile, angle: -70)
// Soft light from the top.
NSGradient(colors: [color(0xFFFFFF, 0.18), color(0xFFFFFF, 0)])!.draw(in: NSRect(x: 100, y: 560, width: 824, height: 364), angle: -90)
// Faint Kad network in the background: nodes and links.
let nodes: [CGPoint] = [CGPoint(x: 178, y: 640), CGPoint(x: 210, y: 470), CGPoint(x: 170, y: 290),
                        CGPoint(x: 846, y: 660), CGPoint(x: 812, y: 470), CGPoint(x: 856, y: 300),
                        CGPoint(x: 300, y: 160), CGPoint(x: 724, y: 160)]
let links = [(0, 1), (1, 2), (3, 4), (4, 5), (2, 6), (5, 7)]
color(0xFFFFFF, 0.13).setStroke()
for (a, b) in links {
    let p = NSBezierPath(); p.move(to: nodes[a]); p.line(to: nodes[b]); p.lineWidth = 6; p.stroke()
}
color(0xFFFFFF, 0.2).setFill()
for n in nodes { NSBezierPath(ovalIn: NSRect(x: n.x - 13, y: n.y - 13, width: 26, height: 26)).fill() }
ctx.restoreGState()

// Mule ears: long and broad, with soft rounded tips that darken toward the end.
func earShape(width: CGFloat, height: CGFloat) -> NSBezierPath {
    let p = NSBezierPath()
    p.move(to: CGPoint(x: -width / 2, y: 0))
    p.curve(to: CGPoint(x: 0, y: height), controlPoint1: CGPoint(x: -width * 0.62, y: height * 0.55), controlPoint2: CGPoint(x: -width * 0.3, y: height))
    p.curve(to: CGPoint(x: width / 2, y: 0), controlPoint1: CGPoint(x: width * 0.3, y: height), controlPoint2: CGPoint(x: width * 0.62, y: height * 0.55))
    p.curve(to: CGPoint(x: -width / 2, y: 0), controlPoint1: CGPoint(x: width / 4, y: -width * 0.2), controlPoint2: CGPoint(x: -width / 4, y: -width * 0.2))
    p.close()
    return p
}

for (base, angle) in [(CGPoint(x: 392, y: 600), CGFloat(20)), (CGPoint(x: 632, y: 600), CGFloat(-20))] {
    ctx.saveGState()
    ctx.translateBy(x: base.x, y: base.y)
    ctx.rotate(by: angle * .pi / 180)
    let outer = earShape(width: 176, height: 310)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -8), blur: 18, color: color(0x1E1B4B, 0.35).cgColor)
    color(0x94826F).setFill()
    outer.fill()
    ctx.restoreGState()
    ctx.saveGState()
    outer.addClip()
    NSGradient(colors: [color(0x3B2F26, 0), color(0x3B2F26, 0.9)])!.draw(in: NSRect(x: -120, y: 170, width: 240, height: 150), angle: 90)
    ctx.restoreGState()
    color(0xEBCFB2).setFill()
    let inner = earShape(width: 84, height: 210)
    inner.transform(using: AffineTransform(translationByX: 0, byY: 10))
    inner.fill()
    ctx.restoreGState()
}

// A slice of bread ("pan"): domed top that overhangs the sides.
let slice = NSBezierPath()
slice.move(to: CGPoint(x: 392, y: 212))
slice.line(to: CGPoint(x: 632, y: 212))
slice.curve(to: CGPoint(x: 706, y: 286), controlPoint1: CGPoint(x: 676, y: 212), controlPoint2: CGPoint(x: 706, y: 242))
slice.line(to: CGPoint(x: 706, y: 520))
slice.curve(to: CGPoint(x: 742, y: 600), controlPoint1: CGPoint(x: 742, y: 540), controlPoint2: CGPoint(x: 750, y: 570))
slice.curve(to: CGPoint(x: 512, y: 712), controlPoint1: CGPoint(x: 730, y: 690), controlPoint2: CGPoint(x: 630, y: 712))
slice.curve(to: CGPoint(x: 282, y: 600), controlPoint1: CGPoint(x: 394, y: 712), controlPoint2: CGPoint(x: 294, y: 690))
slice.curve(to: CGPoint(x: 318, y: 520), controlPoint1: CGPoint(x: 274, y: 570), controlPoint2: CGPoint(x: 282, y: 540))
slice.line(to: CGPoint(x: 318, y: 286))
slice.curve(to: CGPoint(x: 392, y: 212), controlPoint1: CGPoint(x: 318, y: 242), controlPoint2: CGPoint(x: 348, y: 212))
slice.close()

ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -16), blur: 34, color: color(0x1E1B4B, 0.5).cgColor)
color(0xB45309).setFill()
slice.fill()
ctx.restoreGState()
// Crust shading.
ctx.saveGState()
slice.addClip()
NSGradient(colors: [color(0xD97706), color(0x9A3412)])!.draw(in: NSRect(x: 270, y: 200, width: 484, height: 520), angle: -90)
ctx.restoreGState()

// Crumb: the slice shape, inset.
let crumb = slice.copy() as! NSBezierPath
var inset = AffineTransform(translationByX: 512, byY: 462)
inset.scale(x: 0.86, y: 0.87)
inset.translate(x: -512, y: -462)
crumb.transform(using: inset)
ctx.saveGState()
crumb.addClip()
NSGradient(colors: [color(0xFFF3D6), color(0xFADFA4)])!.draw(in: NSRect(x: 270, y: 200, width: 484, height: 520), angle: -90)
// A few air pockets in the crumb.
color(0xE9C584, 0.55).setFill()
for (x, y, r) in [(372.0, 612.0, 9.0), (650.0, 600.0, 7.0), (360.0, 300.0, 8.0), (660.0, 330.0, 10.0), (600.0, 640.0, 6.0), (420.0, 650.0, 6.0)] {
    NSBezierPath(ovalIn: NSRect(x: x - r, y: y - r, width: r * 2, height: r * 2)).fill()
}
ctx.restoreGState()

// Face.
color(0x3B2F26).setFill()
for x in [446.0, 578.0] { NSBezierPath(ovalIn: NSRect(x: x - 23, y: 520, width: 46, height: 50)).fill() }
color(0xFFFFFF).setFill()
for x in [453.0, 585.0] { NSBezierPath(ovalIn: NSRect(x: x - 7, y: 544, width: 15, height: 15)).fill() }
color(0xF59E9E, 0.55).setFill()
for x in [404.0, 620.0] { NSBezierPath(ovalIn: NSRect(x: x - 30, y: 470, width: 60, height: 34)).fill() }

// Download arrow, baked into the crumb.
let arrow = NSBezierPath()
arrow.move(to: CGPoint(x: 512, y: 470)); arrow.line(to: CGPoint(x: 512, y: 300))
arrow.move(to: CGPoint(x: 450, y: 362)); arrow.line(to: CGPoint(x: 512, y: 300)); arrow.line(to: CGPoint(x: 574, y: 362))
arrow.lineWidth = 46
arrow.lineCapStyle = .round
arrow.lineJoinStyle = .round
color(0x9A3412).setStroke()
arrow.stroke()

NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: outPath))
print("wrote \(outPath) (\(size)px)")
