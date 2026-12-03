// What AVFoundation shows for a research video (docs/27): duration, natural
// size, and the frame number (frame_index.py's code) at the given times,
// exact (zero tolerance). Usage: swift avf_frames.swift <video> [seconds...]
import AVFoundation
import CoreGraphics

let args = CommandLine.arguments
let asset = AVURLAsset(url: URL(fileURLWithPath: args[1]))
let sem = DispatchSemaphore(value: 0)
Task {
  let duration = try await asset.load(.duration)
  let track = try await asset.loadTracks(withMediaType: .video).first!
  let size = try await track.load(.naturalSize)
  let transform = try await track.load(.preferredTransform)
  let frames = try await track.load(.nominalFrameRate)
  print("duration=\(String(format: "%.4f", duration.seconds)) size=\(Int(size.width))x\(Int(size.height)) fps=\(frames) transform=\(transform.a),\(transform.b),\(transform.c),\(transform.d)")
  let gen = AVAssetImageGenerator(asset: asset)
  gen.requestedTimeToleranceBefore = .zero
  gen.requestedTimeToleranceAfter = .zero
  var out: [String] = []
  for t in args.dropFirst(2).compactMap(Double.init) {
    let (img, actual) = try await gen.image(at: CMTime(seconds: t, preferredTimescale: 600))
    out.append("\(t)->\(index(img)) @\(String(format: "%.4f", actual.seconds)) \(img.width)x\(img.height) split=\(split(img))")
  }
  print(out.joined(separator: "  "))
  sem.signal()
}
sem.wait()

func index(_ img: CGImage) -> Int {
  // The image's own bytes, no colour conversion: the first channel of RGB(A)
  // carries the grey value (cb = cr = 128).
  let data = img.dataProvider!.data! as Data
  let bpr = img.bytesPerRow, bpp = img.bitsPerPixel / 8
  let w = img.width, h = img.height
  func step(_ x: Int) -> Int {
    let v = Double(data[(h / 2) * bpr + x * bpp + (img.alphaInfo == .first || img.alphaInfo == .premultipliedFirst || img.alphaInfo == .noneSkipFirst ? 1 : 0)])
    let tv = v * 219 / 255 + 16
    return Int(((tv - 22) / 12).rounded())
  }
  return step(w / 4) + 16 * step(3 * w / 4)
}

/// Where the two grey halves meet on the middle row (the crop test).
func split(_ img: CGImage) -> Int {
  let data = img.dataProvider!.data! as Data
  let bpr = img.bytesPerRow, bpp = img.bitsPerPixel / 8, h = img.height
  let skip = (img.alphaInfo == .first || img.alphaInfo == .premultipliedFirst || img.alphaInfo == .noneSkipFirst) ? 1 : 0
  for x in 1..<img.width where abs(Int(data[(h / 2) * bpr + x * bpp + skip]) - Int(data[(h / 2) * bpr + (x - 1) * bpp + skip])) > 20 {
    return x
  }
  return -1
}
