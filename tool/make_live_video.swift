// Makes the paired video of a Live Photo for a still that carries Apple's
// ContentIdentifier (MakerNote), so the in-place tests can create a real
// Live Photo from a photo plus this video (EDIT-06, docs/17-TODO T-18).
// Photos pairs the two when the video's com.apple.quicktime.content.identifier
// matches the still's and the video has a still-image-time metadata track.
// The frames are the still itself, scaled down, for 1.5 seconds.
// Usage: swift tool/make_live_video.swift <still.heic> <out.mov> [--synthetic]
import AVFoundation
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

func fail(_ message: String) -> Never {
  FileHandle.standardError.write(Data((message + "\n").utf8))
  exit(1)
}

let args = CommandLine.arguments
guard args.count == 3 || (args.count == 4 && args[3] == "--synthetic") else {
  fail("usage: make_live_video.swift <still> <out.mov> [--synthetic]")
}
let stillURL = URL(fileURLWithPath: args[1])
let outURL = URL(fileURLWithPath: args[2])
try? FileManager.default.removeItem(at: outURL)

if args.count == 4 {
  guard let space = CGColorSpace(name: CGColorSpace.sRGB),
        let context = CGContext(data: nil, width: 80, height: 64, bitsPerComponent: 8,
                                bytesPerRow: 0, space: space,
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
        let target = CGImageDestinationCreateWithURL(stillURL as CFURL,
                                                    UTType.heic.identifier as CFString, 1, nil)
  else { fail("cannot create the synthetic still") }
  context.setFillColor(red: 0.1, green: 0.3, blue: 0.7, alpha: 1)
  context.fill(CGRect(x: 0, y: 0, width: 80, height: 64))
  context.setFillColor(red: 0.8, green: 0.2, blue: 0.08, alpha: 1)
  context.fill(CGRect(x: 0, y: 32, width: 40, height: 32))
  guard let image = context.makeImage() else { fail("no synthetic pixels") }
  let properties = [kCGImagePropertyMakerAppleDictionary: ["17": UUID().uuidString]]
  CGImageDestinationAddImage(target, image, properties as CFDictionary)
  guard CGImageDestinationFinalize(target) else { fail("cannot encode the synthetic still") }
}

guard let source = CGImageSourceCreateWithURL(stillURL as CFURL, nil),
      let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
      let apple = props[kCGImagePropertyMakerAppleDictionary] as? [String: Any],
      let identifier = apple["17"] as? String
else { fail("the still has no Apple ContentIdentifier (MakerNote 17)") }

// Upright frames at most 1440 px on the long side.
let thumbOptions: [CFString: Any] = [
  kCGImageSourceCreateThumbnailFromImageAlways: true,
  kCGImageSourceCreateThumbnailWithTransform: true,
  kCGImageSourceThumbnailMaxPixelSize: 1440,
]
guard let frame = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary)
else { fail("cannot decode the still") }
let width = frame.width & ~1
let height = frame.height & ~1

let writer = try AVAssetWriter(outputURL: outURL, fileType: .mov)
let idItem = AVMutableMetadataItem()
idItem.keySpace = .quickTimeMetadata
idItem.key = "com.apple.quicktime.content.identifier" as NSString
idItem.value = identifier as NSString
idItem.dataType = kCMMetadataBaseDataType_UTF8 as String
writer.metadata = [idItem]

let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
  AVVideoCodecKey: AVVideoCodecType.h264,
  AVVideoWidthKey: width,
  AVVideoHeightKey: height,
])
video.expectsMediaDataInRealTime = false
let pixels = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
  kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
  kCVPixelBufferWidthKey as String: width,
  kCVPixelBufferHeightKey as String: height,
])

let spec: [String: Any] = [
  kCMMetadataFormatDescriptionMetadataSpecificationKey_Identifier as String:
    "mdta/com.apple.quicktime.still-image-time",
  kCMMetadataFormatDescriptionMetadataSpecificationKey_DataType as String:
    kCMMetadataBaseDataType_SInt8 as String,
]
var hint: CMFormatDescription?
CMMetadataFormatDescriptionCreateWithMetadataSpecifications(
  allocator: kCFAllocatorDefault, metadataType: kCMMetadataFormatType_Boxed,
  metadataSpecifications: [spec] as CFArray, formatDescriptionOut: &hint)
let stillTime = AVAssetWriterInput(mediaType: .metadata, outputSettings: nil, sourceFormatHint: hint)
let stillAdaptor = AVAssetWriterInputMetadataAdaptor(assetWriterInput: stillTime)

writer.add(video)
writer.add(stillTime)
guard writer.startWriting() else { fail("writer: \(writer.error?.localizedDescription ?? "?")") }
writer.startSession(atSourceTime: .zero)

let fps: Int32 = 30
let frames = 45
let context = CIContext()
let image = CIImage(cgImage: frame)
for index in 0..<frames {
  while !video.isReadyForMoreMediaData { usleep(1000) }
  var buffer: CVPixelBuffer?
  CVPixelBufferPoolCreatePixelBuffer(nil, pixels.pixelBufferPool!, &buffer)
  guard let buffer else { fail("no pixel buffer") }
  context.render(image, to: buffer)
  pixels.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(index), timescale: fps))
}
video.markAsFinished()

let marker = AVMutableMetadataItem()
marker.keySpace = .quickTimeMetadata
marker.key = "com.apple.quicktime.still-image-time" as NSString
marker.value = -1 as NSNumber
marker.dataType = kCMMetadataBaseDataType_SInt8 as String
// The still is the middle frame.
let middle = CMTime(value: CMTimeValue(frames / 2), timescale: fps)
while !stillTime.isReadyForMoreMediaData { usleep(1000) }
stillAdaptor.append(AVTimedMetadataGroup(
  items: [marker], timeRange: CMTimeRange(start: middle, duration: CMTime(value: 1, timescale: fps))))
stillTime.markAsFinished()

let done = DispatchSemaphore(value: 0)
writer.endSession(atSourceTime: CMTime(value: CMTimeValue(frames), timescale: fps))
writer.finishWriting { done.signal() }
done.wait()
guard writer.status == .completed else {
  fail("writer: \(writer.error?.localizedDescription ?? "?")")
}
print("\(outURL.path) \(width)x\(height) content.identifier=\(identifier)")
