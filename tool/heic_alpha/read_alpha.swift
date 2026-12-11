// Reads a HEIF with ImageIO and compares its alpha with the IMG-19 study
// pattern (ramp on top, 50 px blocks below). Usage: swiftc -O read_alpha.swift
// -o read_alpha && ./read_alpha merged.heic
import Foundation
import ImageIO
import CoreGraphics
let url = URL(fileURLWithPath: CommandLine.arguments[1])
guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
      let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { print("decode failed"); exit(1) }
let w = img.width, h = img.height
print("size \(w)x\(h) alphaInfo \(img.alphaInfo.rawValue)")
var buf = [UInt8](repeating: 0, count: w * h * 4)
let ctx = CGContext(data: &buf, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
func expected(_ x: Int, _ y: Int) -> Int { y < h / 2 ? Int((Double(x) * 255 / Double(w - 1)).rounded()) : ((x / 50 + y / 50) % 2 == 0 ? 0 : 255) }
var worst = 0, sum = 0
var greenErr = 0, greenN = 0
for y in 0..<h { for x in 0..<w {
  let i = (y * w + x) * 4; let a = Int(buf[i + 3])
  let d = abs(a - expected(x, y)); worst = max(worst, d); sum += d
  if y < h / 2 && a >= 128 { // unpremultiplied red channel should be 200
    let r = Int((Double(buf[i]) * 255 / Double(a)).rounded()); greenErr = max(greenErr, abs(r - 200)); greenN += 1 }
}}
print("alpha worst \(worst) mean \(Double(sum) / Double(w * h))")
print("red (expect 200) worst error where alpha>=128: \(greenErr) over \(greenN) px")
for (x, y) in [(0, 10), (275, 10), (550, 10), (825, 10), (1099, 10), (25, 375), (75, 375)] {
  let i = (y * w + x) * 4; print("at \(x),\(y): rgba \(buf[i]),\(buf[i+1]),\(buf[i+2]),\(buf[i+3]) expect a=\(expected(x, y))")
}
