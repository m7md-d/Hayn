import CoreGraphics
import CoreImage
import Foundation
import ImageIO

let input = URL(fileURLWithPath: CommandLine.arguments[1])
let output = URL(fileURLWithPath: CommandLine.arguments[2])
let options = [kCGImageSourceDecodeRequest: kCGImageSourceDecodeToSDR] as CFDictionary
guard let source = CGImageSourceCreateWithURL(input as CFURL, nil),
      let mapped = CGImageSourceCreateImageAtIndex(source, 0, options),
      let sRGB = CGColorSpace(name: CGColorSpace.sRGB) else {
    throw CocoaError(.fileReadCorruptFile)
}
let facts = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
let orientation = facts?[kCGImagePropertyOrientation] as? Int32 ?? 1
let image = CIImage(cgImage: mapped).oriented(forExifOrientation: orientation)
try CIContext().writePNGRepresentation(of: image, to: output, format: .RGBA8, colorSpace: sRGB)
