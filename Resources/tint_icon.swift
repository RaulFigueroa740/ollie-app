// Ollie Local's icon: Ollie's icon with the hue turned toward green, so the two are easy to tell apart.
// Usage: tint_icon in.png out.png
import AppKit
import CoreImage

let args = CommandLine.arguments
guard args.count == 3, let img = CIImage(contentsOf: URL(fileURLWithPath: args[1])) else {
    FileHandle.standardError.write("usage: tint_icon in.png out.png\n".data(using: .utf8)!); exit(1)
}
let hue = CIFilter(name: "CIHueAdjust")!
hue.setValue(img, forKey: kCIInputImageKey)
hue.setValue(-2.2, forKey: kCIInputAngleKey)   // violet → green
let ctx = CIContext()
let out = hue.outputImage!
try! ctx.writePNGRepresentation(of: out, to: URL(fileURLWithPath: args[2]), format: .RGBA8,
                                colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
