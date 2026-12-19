import AppKit
import CoreGraphics

// 1024x1024 app icon: dark navy background, glowing cyan HUD rings, and a pair of glasses in the middle.
let size = 1024
let cs = CGColorSpaceCreateDeviceRGB()
let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                    space: cs, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
let c = CGPoint(x: 512, y: 512)
func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor { CGColor(red: r, green: g, blue: b, alpha: a) }
let cyan = rgb(0.35, 0.85, 1.0)

// Background
let bg = CGGradient(colorsSpace: cs, colors: [rgb(0.05, 0.12, 0.22), rgb(0.01, 0.02, 0.05)] as CFArray, locations: [0, 1])!
ctx.drawRadialGradient(bg, startCenter: c, startRadius: 0, endCenter: c, endRadius: 720, options: .drawsAfterEndLocation)

// Soft glow in the centre
let glow = CGGradient(colorsSpace: cs, colors: [rgb(0.3, 0.8, 1, 0.35), rgb(0.3, 0.8, 1, 0)] as CFArray, locations: [0, 1])!
ctx.drawRadialGradient(glow, startCenter: c, startRadius: 0, endCenter: c, endRadius: 420, options: [])

func ring(_ r: CGFloat, width: CGFloat, alpha: CGFloat, from: CGFloat = 0, to: CGFloat = 360) {
    ctx.setStrokeColor(cyan.copy(alpha: alpha)!)
    ctx.setLineWidth(width)
    ctx.setLineCap(.round)
    ctx.setShadow(offset: .zero, blur: 24, color: cyan.copy(alpha: 0.9))
    ctx.addArc(center: c, radius: r, startAngle: from * .pi / 180, endAngle: to * .pi / 180, clockwise: false)
    ctx.strokePath()
}

// Outer segmented ring
for i in 0..<6 {
    let start = CGFloat(i) * 60 + 8
    ring(400, width: 16, alpha: 0.9, from: start, to: start + 44)
}
// Tick marks
ctx.setShadow(offset: .zero, blur: 8, color: cyan)
for i in 0..<72 {
    let a = CGFloat(i) * 5 * .pi / 180
    let long = i % 6 == 0
    let r1: CGFloat = 348, r2: CGFloat = long ? 318 : 334
    ctx.setStrokeColor(cyan.copy(alpha: long ? 0.9 : 0.45)!)
    ctx.setLineWidth(long ? 6 : 3)
    ctx.move(to: CGPoint(x: c.x + cos(a) * r1, y: c.y + sin(a) * r1))
    ctx.addLine(to: CGPoint(x: c.x + cos(a) * r2, y: c.y + sin(a) * r2))
    ctx.strokePath()
}
// Inner rings
ring(285, width: 5, alpha: 0.6)
ring(255, width: 10, alpha: 0.95, from: 200, to: 340)
ring(255, width: 10, alpha: 0.95, from: 20, to: 160)

// Glasses: two rounded lenses and a bridge
ctx.setShadow(offset: .zero, blur: 30, color: cyan)
ctx.setStrokeColor(rgb(0.85, 0.97, 1))
ctx.setLineWidth(22)
ctx.setLineJoin(.round)
let lensW: CGFloat = 150, lensH: CGFloat = 110, gap: CGFloat = 46, y = c.y - lensH / 2 - 6
for x in [c.x - gap / 2 - lensW, c.x + gap / 2] {
    let lens = CGPath(roundedRect: CGRect(x: x, y: y, width: lensW, height: lensH), cornerWidth: 46, cornerHeight: 46, transform: nil)
    ctx.addPath(lens)
    ctx.strokePath()
    ctx.addPath(lens)
    ctx.setFillColor(cyan.copy(alpha: 0.18)!)
    ctx.fillPath()
}
ctx.move(to: CGPoint(x: c.x - gap / 2, y: y + lensH - 22))
ctx.addQuadCurve(to: CGPoint(x: c.x + gap / 2, y: y + lensH - 22), control: CGPoint(x: c.x, y: y + lensH + 8))
ctx.strokePath()

let image = ctx.makeImage()!
let rep = NSBitmapImageRep(cgImage: image)
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
print("ok")
