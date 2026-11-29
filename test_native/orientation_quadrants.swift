import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Orientation test images and their automatic checker. Apple ImageIO is the
// independent writer and reader here (it is not Hayn's code).
//
// The canonical picture, as a viewer must SHOW it: landscape 400×300, four
// solid quadrants — red top-left, green top-right, blue bottom-left, yellow
// bottom-right. A wrong rotation or mirror always moves at least one colour.
//
//   make  <dir>          write q-<fmt>-o<1..8>.<ext> for jpeg/heic/avif: the
//                        stored pixels are pre-transformed so that a reader
//                        honouring orientation <o> shows the canonical picture.
//   check <file|dir>...  read each file as a viewer does (ImageIO, orientation
//                        applied) and require the canonical picture. Exit 1 on
//                        any mismatch.
//   layout <file>...     print what ImageIO shows, without judging.

let W = 400, H = 300
let names = ["red", "green", "blue", "yellow"]
let rgb: [(UInt8, UInt8, UInt8)] = [(230, 20, 20), (20, 200, 20), (20, 40, 230), (240, 220, 20)]

func canonical() -> [UInt8] {
  var px = [UInt8](repeating: 255, count: W * H * 4)
  for y in 0..<H {
    for x in 0..<W {
      let q = (y < H / 2 ? 0 : 2) + (x < W / 2 ? 0 : 1)
      let i = (y * W + x) * 4
      (px[i], px[i + 1], px[i + 2]) = rgb[q]
    }
  }
  return px
}

/// Display image for EXIF orientation `o` applied to stored `src` (w×h).
func apply(_ o: Int, _ src: [UInt8], _ w: Int, _ h: Int) -> ([UInt8], Int, Int) {
  let swap = o >= 5
  let (dw, dh) = swap ? (h, w) : (w, h)
  var out = [UInt8](repeating: 255, count: dw * dh * 4)
  for y in 0..<dh {
    for x in 0..<dw {
      let (sx, sy): (Int, Int)
      switch o {
      case 2: (sx, sy) = (w - 1 - x, y)
      case 3: (sx, sy) = (w - 1 - x, h - 1 - y)
      case 4: (sx, sy) = (x, h - 1 - y)
      case 5: (sx, sy) = (y, x)
      case 6: (sx, sy) = (y, h - 1 - x)
      case 7: (sx, sy) = (w - 1 - y, h - 1 - x)
      case 8: (sx, sy) = (w - 1 - y, x)
      default: (sx, sy) = (x, y)
      }
      let s = (sy * w + sx) * 4, d = (y * dw + x) * 4
      out[d..<d + 4] = src[s..<s + 4]
    }
  }
  return (out, dw, dh)
}

func cgImage(_ px: [UInt8], _ w: Int, _ h: Int) -> CGImage {
  let data = CFDataCreate(nil, px, px.count)!
  return CGImage(
    width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
    space: CGColorSpace(name: CGColorSpace.sRGB)!,
    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
    provider: CGDataProvider(data: data)!, decode: nil, shouldInterpolate: false,
    intent: .defaultIntent)!
}

func make(_ dir: URL) throws {
  try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
  let base = canonical()
  let inverse = [1: 1, 2: 2, 3: 3, 4: 4, 5: 5, 6: 8, 7: 7, 8: 6]
  for (fmt, ext, type) in [("jpeg", "jpg", UTType.jpeg), ("heic", "heic", .heic), ("avif", "avif", UTType("public.avif")!)] {
    for o in 1...8 {
      let (stored, sw, sh) = apply(inverse[o]!, base, W, H)
      let url = dir.appendingPathComponent("q-\(fmt)-o\(o).\(ext)")
      guard let dest = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil) else {
        fatalError("ImageIO cannot write \(fmt)")
      }
      CGImageDestinationAddImage(dest, cgImage(stored, sw, sh), [
        kCGImagePropertyOrientation: o,
        kCGImageDestinationLossyCompressionQuality: 0.95,
      ] as CFDictionary)
      precondition(CGImageDestinationFinalize(dest), "write failed: \(url.lastPathComponent)")
    }
  }
  print("wrote 24 files to \(dir.path)")
}

/// What a viewer shows: dimensions and the colour at each quadrant centre.
func shown(_ url: URL) -> (w: Int, h: Int, quads: [String])? {
  guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
    let img = CGImageSourceCreateThumbnailAtIndex(src, 0, [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: 4096,
    ] as CFDictionary)
  else { return nil }
  let w = img.width, h = img.height
  var px = [UInt8](repeating: 0, count: w * h * 4)
  let ctx = CGContext(
    data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
    space: CGColorSpace(name: CGColorSpace.sRGB)!,
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
  ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
  var quads: [String] = []
  for (fx, fy) in [(0.25, 0.25), (0.75, 0.25), (0.25, 0.75), (0.75, 0.75)] {
    let i = (Int(Double(h) * fy) * w + Int(Double(w) * fx)) * 4
    let c = (Int(px[i]), Int(px[i + 1]), Int(px[i + 2]))
    let best = rgb.indices.min { a, b in
      func d(_ k: Int) -> Int {
        let r = rgb[k]
        return (Int(r.0) - c.0) * (Int(r.0) - c.0) + (Int(r.1) - c.1) * (Int(r.1) - c.1)
          + (Int(r.2) - c.2) * (Int(r.2) - c.2)
      }
      return d(a) < d(b)
    }!
    quads.append(names[best])
  }
  return (w, h, quads)
}

func files(_ args: ArraySlice<String>) -> [URL] {
  args.flatMap { a -> [URL] in
    let u = URL(fileURLWithPath: a)
    var isDir: ObjCBool = false
    FileManager.default.fileExists(atPath: a, isDirectory: &isDir)
    guard isDir.boolValue else { return [u] }
    let items = (try? FileManager.default.contentsOfDirectory(atPath: a)) ?? []
    return items.filter { !$0.hasPrefix(".") }.sorted().map { u.appendingPathComponent($0) }
  }
}

let args = CommandLine.arguments
guard args.count >= 3 else { fatalError("usage: make <dir> | check <file|dir>... | layout <file>...") }
switch args[1] {
case "make":
  try make(URL(fileURLWithPath: args[2]))
case "check", "layout":
  var bad = 0
  for u in files(args[2...]) {
    guard let s = shown(u) else {
      print("UNREADABLE  \(u.lastPathComponent)")
      bad += 1
      continue
    }
    let ok = s.w > s.h && s.quads == names
    if args[1] == "check" && !ok { bad += 1 }
    let verdict = args[1] == "check" ? (ok ? "OK   " : "WRONG") : "     "
    print("\(verdict) \(u.lastPathComponent)  \(s.w)x\(s.h)  \(s.quads.joined(separator: " "))")
  }
  if args[1] == "check" {
    print(bad == 0 ? "all upright" : "\(bad) wrong")
    exit(bad == 0 ? 0 : 1)
  }
default:
  fatalError("unknown command \(args[1])")
}
