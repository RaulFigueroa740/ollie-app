// Ollie Local's icon: Ollie's black-and-white icon in green, so the two are easy to tell apart.
// Usage: tint_icon in.png out.png
import AppKit
import CoreImage

let args = CommandLine.arguments
guard args.count == 3, let img = CIImage(contentsOf: URL(fileURLWithPath: args[1])) else {
    FileHandle.standardError.write("usage: tint_icon in.png out.png\n".data(using: .utf8)!); exit(1)
}
let mono = CIFilter(name: "CIColorMonochrome")!
mono.setValue(img, forKey: kCIInputImageKey)
mono.setValue(CIColor(red: 0.36, green: 0.92, blue: 0.6), forKey: kCIInputColorKey)
mono.setValue(1.0, forKey: kCIInputIntensityKey)
let ctx = CIContext()
let out = mono.outputImage!
try! ctx.writePNGRepresentation(of: out, to: URL(fileURLWithPath: args[2]), format: .RGBA8,
                                colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
