import AVFoundation
import Foundation

let args = CommandLine.arguments
let asset = AVURLAsset(url: URL(fileURLWithPath: args[1]), options: [
  AVURLAssetPreferPreciseDurationAndTimingKey: true,
])
let expected = Double(args[2])!
let track = try await asset.loadTracks(withMediaType: .audio).first
let audioEnd = try await track?.load(.timeRange).end.seconds
guard let audioEnd, abs(audioEnd - expected) <= 0.001 else {
  FileHandle.standardError.write(Data("Audio end \(String(describing: audioEnd)), expected \(expected)\n".utf8))
  exit(1)
}
print("AVFoundation audio end: \(audioEnd) s")
