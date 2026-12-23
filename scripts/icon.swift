import AppKit
import CoreGraphics

// 1024x1024 app icon: black background, a white glasses frame (front view), nothing else.
// swift scripts/icon.swift App/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png
let size = 1024
let cs = CGColorSpaceCreateDeviceRGB()
let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                    space: cs, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
ctx.setFillColor(CGColor(gray: 0, alpha: 1))
ctx.fill(CGRect(x: 0, y: 0, width: size, height: size))

let white = CGColor(gray: 1, alpha: 1)
let cx: CGFloat = 512, cy: CGFloat = 500 // y grows upwards
ctx.setStrokeColor(white)
ctx.setLineJoin(.round)
ctx.setLineCap(.round)

/// A polygon with rounded corners (radius per corner), drawn with tangent arcs so every corner is smooth.
func rounded(_ pts: [CGPoint], _ radii: [CGFloat]) -> CGPath {
    let p = CGMutablePath()
    let n = pts.count
    let mid = CGPoint(x: (pts[n - 1].x + pts[0].x) / 2, y: (pts[n - 1].y + pts[0].y) / 2)
    p.move(to: mid)
    for i in 0..<n { p.addArc(tangent1End: pts[i], tangent2End: pts[(i + 1) % n], radius: radii[i]) }
    p.closeSubpath()
    return p
}

// Wayfarer-like lenses: wide flat top, tapering towards rounder bottom corners.
let inner: CGFloat = 40, topW: CGFloat = 290, botInset: CGFloat = 30, top = cy + 105, bottom = cy - 115
ctx.setLineWidth(36)
for side: CGFloat in [-1, 1] {
    let xi = cx + side * inner, xo = cx + side * (inner + topW)
    let pts = [CGPoint(x: xi, y: top), CGPoint(x: xo, y: top),
               CGPoint(x: xo - side * botInset, y: bottom), CGPoint(x: xi + side * 12, y: bottom)]
    ctx.addPath(rounded(pts, [24, 40, 95, 80]))
    ctx.strokePath()
}

// Thicker brow across the tops, joined by the bridge.
ctx.setLineWidth(52)
ctx.move(to: CGPoint(x: cx - inner - topW + 20, y: top - 4))
ctx.addLine(to: CGPoint(x: cx - inner - 10, y: top - 4))
ctx.addQuadCurve(to: CGPoint(x: cx + inner + 10, y: top - 4), control: CGPoint(x: cx, y: top + 26))
ctx.addLine(to: CGPoint(x: cx + inner + topW - 20, y: top - 4))
ctx.strokePath()

let image = ctx.makeImage()!
let rep = NSBitmapImageRep(cgImage: image)
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
print("ok")
