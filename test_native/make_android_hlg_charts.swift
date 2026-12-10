import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

let directory = URL(fileURLWithPath: CommandLine.arguments[1])
let linear = CGColorSpace(name: CGColorSpace.extendedLinearITUR_2020)!
let hlg = CGColorSpace(name: CGColorSpace.itur_2100_HLG)!
let context = CIContext(options: [.workingColorSpace: linear])
let levels: [Float] = [0.005, 0.02, 0.05, 0.1, 0.18, 0.35, 0.6, 0.85, 1.0, 1.3, 1.7, 2.2, 3, 4, 6, 9]
let colors: [(Float, Float, Float)] = [
    (1.0, 0.05, 0.05), (0.05, 1, 0.05), (0.05, 0.05, 1), (1, 1, 0.05),
    (0.05, 1, 1), (1, 0.05, 1), (0.8, 0.36, 0.2), (0.18, 0.18, 0.18),
]
let width = 768, height = 256
var pixels = [Float](repeating: 1, count: width * height * 4)
for y in 0..<height {
    for x in 0..<width {
        let index = (y * width + x) * 4
        let light = levels[x / 48]
        let color = y < height / 2 ? (1 as Float, 1 as Float, 1 as Float) : colors[x / 96]
        pixels[index] = light * color.0
        pixels[index + 1] = light * color.1
        pixels[index + 2] = light * color.2
    }
}
let data = pixels.withUnsafeBytes { Data($0) }
let chart = CIImage(bitmapData: data, bytesPerRow: width * 16,
                    size: CGSize(width: width, height: height),
                    format: .RGBAf, colorSpace: linear)
for scale in [1, 5] {
    let frame = chart.transformed(by: CGAffineTransform(scaleX: CGFloat(scale), y: CGFloat(scale)))
    try context.writeHEIF10Representation(of: frame,
        to: directory.appendingPathComponent(scale == 1 ? "android_hlg_chart.heic" : "android_hlg_grid.heic"),
        colorSpace: hlg, options: [:])
}
