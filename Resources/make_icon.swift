// Renders Ollie's 1024×1024 app icon: a glowing glass orb on a dark rounded square.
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
ctx.addPath(bodyPath); ctx.setFillColor(c(0x0A0816)); ctx.fillPath()
ctx.restoreGState()

ctx.saveGState()
ctx.addPath(bodyPath); ctx.clip()
let bg = CGGradient(colorsSpace: cs, colors: [c(0x1E1548), c(0x0B0918), c(0x06060C)] as CFArray, locations: [0, 0.55, 1])!
ctx.drawLinearGradient(bg, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])
radial(512, 500, 430, [c(0x7C3AED, 0.55), c(0x6366F1, 0.18), c(0x6366F1, 0)], [0, 0.5, 1])
radial(512, 180, 300, [c(0x22D3EE, 0.22), c(0x22D3EE, 0)])

// Orb
let R: CGFloat = 255
let cx: CGFloat = 512, cy: CGFloat = 520
ctx.saveGState()
ctx.addEllipse(in: CGRect(x: cx - R, y: cy - R, width: 2 * R, height: 2 * R)); ctx.clip()
radial(cx, cy, R * 1.05, [c(0x8B5CF6), c(0x4F46E5), c(0x1E1B4B)], [0, 0.6, 1])
radial(cx - 95, cy + 70, 250, [c(0x22D3EE, 0.95), c(0x22D3EE, 0)])
radial(cx + 110, cy - 90, 240, [c(0xEC4899, 0.9), c(0xEC4899, 0)])
radial(cx + 60, cy + 120, 170, [c(0xA855F7, 0.8), c(0xA855F7, 0)])
radial(cx - 40, cy - 140, 160, [c(0x3B82F6, 0.7), c(0x3B82F6, 0)])
// rim darkening
let rim = CGGradient(colorsSpace: cs, colors: [c(0x000000, 0), c(0x000000, 0), c(0x0B0620, 0.55)] as CFArray, locations: [0, 0.72, 1])!
ctx.drawRadialGradient(rim, startCenter: CGPoint(x: cx, y: cy), startRadius: 0, endCenter: CGPoint(x: cx, y: cy), endRadius: R, options: [])
// glass highlight
radial(cx - 85, cy + 105, 150, [c(0xFFFFFF, 0.9), c(0xFFFFFF, 0.25), c(0xFFFFFF, 0)], [0, 0.4, 1])
radial(cx + 120, cy - 150, 70, [c(0xFFFFFF, 0.25), c(0xFFFFFF, 0)])
ctx.restoreGState()

// Rim stroke
ctx.setLineWidth(5)
ctx.setStrokeColor(c(0xFFFFFF, 0.35))
ctx.strokeEllipse(in: CGRect(x: cx - R + 2.5, y: cy - R + 2.5, width: 2 * R - 5, height: 2 * R - 5))

// Orbit ring
ctx.setLineCap(.round)
ctx.setLineWidth(14)
ctx.setStrokeColor(c(0xC4B5FD, 0.9))
ctx.addArc(center: CGPoint(x: cx, y: cy), radius: R + 58, startAngle: .pi * 0.15, endAngle: .pi * 0.62, clockwise: false)
ctx.strokePath()
ctx.setLineWidth(9)
ctx.setStrokeColor(c(0x67E8F9, 0.75))
ctx.addArc(center: CGPoint(x: cx, y: cy), radius: R + 58, startAngle: .pi * 1.15, endAngle: .pi * 1.38, clockwise: false)
ctx.strokePath()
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
