// Renders Ollie's 1024×1024 app icon: the white orb on a black rounded square.
import AppKit

let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon_1024.png"
let size = 1024
let cs = CGColorSpaceCreateDeviceRGB()
let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                    space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!

func c(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(red: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255,
            blue: CGFloat(hex & 0xff) / 255, alpha: a)
}
func radial(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat, _ colors: [CGColor], _ locs: [CGFloat]? = nil) {
    let g = CGGradient(colorsSpace: cs, colors: colors as CFArray, locations: locs)!
    ctx.drawRadialGradient(g, startCenter: CGPoint(x: x, y: y), startRadius: 0,
                           endCenter: CGPoint(x: x, y: y), endRadius: r, options: [])
}

// Background squircle (macOS icon grid: 824pt body inside 1024 canvas)
let body = CGRect(x: 100, y: 100, width: 824, height: 824)
let bodyPath = CGPath(roundedRect: body, cornerWidth: 186, cornerHeight: 186, transform: nil)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 30, color: c(0x000000, 0.45))
ctx.addPath(bodyPath); ctx.setFillColor(c(0x0A0A0B)); ctx.fillPath()
ctx.restoreGState()

ctx.saveGState()
ctx.addPath(bodyPath); ctx.clip()
let bg = CGGradient(colorsSpace: cs, colors: [c(0x1C1C1F), c(0x0A0A0B)] as CFArray, locations: [0, 1])!
ctx.drawLinearGradient(bg, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])

// Orb: one sphere lit from the upper left, like OrbView (Sources/Ink.swift).
let R: CGFloat = 250, cx: CGFloat = 512, cy: CGFloat = 512
let ball = CGRect(x: cx - R, y: cy - R, width: 2 * R, height: 2 * R)
ctx.saveGState()
ctx.addEllipse(in: ball); ctx.clip()
radial(cx - R * 0.27, cy + R * 0.37, R * 1.62, [c(0xFFFFFF), c(0xF4F4F6), c(0xB4B4BB), c(0x3E3E44)], [0, 0.34, 0.68, 1])
radial(cx + R * 0.6, cy - R * 0.82, R * 0.62, [c(0xFFFFFF, 0.32), c(0xFFFFFF, 0)])
ctx.restoreGState()
ctx.setLineWidth(5)
ctx.setStrokeColor(c(0xFFFFFF, 0.3))
ctx.strokeEllipse(in: ball.insetBy(dx: 2.5, dy: 2.5))
ctx.restoreGState()

// Subtle top edge highlight on the squircle
ctx.addPath(bodyPath)
ctx.setLineWidth(3)
ctx.setStrokeColor(c(0xFFFFFF, 0.12))
ctx.strokePath()

let img = ctx.makeImage()!
let rep = NSBitmapImageRep(cgImage: img)
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
print("wrote \(out)")
