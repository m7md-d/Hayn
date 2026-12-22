import CoreML
import CoreMedia
import CoreVideo
import Foundation

/// QuickSRNet-Small ×2 on upright SDR pixels. Export owns one instance and
/// processes one frame at a time. Four input pixels cover the receptive field.
final class QuickSRNetVideo {
  private static let side = 512
  private static let halo = 4
  private let model: MLModel
  private let input: MLMultiArray
  private let features: MLDictionaryFeatureProvider
  private let pool: CVPixelBufferPool

  static func loadModel() throws -> MLModel {
    guard let url = Bundle.main.url(
      forResource: "quicksrnet_x2", withExtension: "mlmodelc", subdirectory: "Models/QuickSRNet"
    ) else { throw Self.error(1) }
    let configuration = MLModelConfiguration()
    // iOS 15 exposes the Neural Engine through .all.
    if #available(iOS 16.0, macOS 13.0, *) {
      configuration.computeUnits = .cpuAndNeuralEngine
    } else {
      configuration.computeUnits = .all
    }
    return try MLModel(contentsOf: url, configuration: configuration)
  }

  init(width: Int, height: Int) throws {
    model = try Self.loadModel()
    input = try MLMultiArray(shape: [1, 3, NSNumber(value: Self.side), NSNumber(value: Self.side)],
                             dataType: .float32)
    features = try MLDictionaryFeatureProvider(dictionary: ["frame": MLFeatureValue(multiArray: input)])
    var created: CVPixelBufferPool?
    let attributes = [
      kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
      kCVPixelBufferWidthKey as String: width,
      kCVPixelBufferHeightKey as String: height,
      kCVPixelBufferIOSurfacePropertiesKey as String: [:],
    ] as [String: Any]
    guard CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &created) == kCVReturnSuccess,
          let created else { throw Self.error(2) }
    pool = created
  }

  func upscale(_ sample: CMSampleBuffer, cancelled: () -> Bool) throws -> CMSampleBuffer {
    guard let source = CMSampleBufferGetImageBuffer(sample),
          CVPixelBufferGetPixelFormatType(source) == kCVPixelFormatType_32BGRA else { throw Self.error(3) }
    var buffer: CVPixelBuffer?
    guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess,
          let buffer else { throw Self.error(2) }
    guard CVPixelBufferGetWidth(buffer) == 2 * CVPixelBufferGetWidth(source),
          CVPixelBufferGetHeight(buffer) == 2 * CVPixelBufferGetHeight(source) else { throw Self.error(3) }
    try render(source, into: buffer, cancelled: cancelled)
    CVBufferPropagateAttachments(source, buffer)
    // Aperture and pixel-aspect attachments describe the input buffer's size.
    CVBufferRemoveAttachment(buffer, kCVImageBufferCleanApertureKey)
    CVBufferRemoveAttachment(buffer, kCVImageBufferPixelAspectRatioKey)
    CVBufferRemoveAttachment(buffer, kCVImageBufferDisplayDimensionsKey)

    var format: CMVideoFormatDescription?
    guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: buffer,
                                                       formatDescriptionOut: &format) == noErr,
          let format else { throw Self.error(4) }
    var timing = CMSampleTimingInfo(duration: CMSampleBufferGetDuration(sample),
                                   presentationTimeStamp: CMSampleBufferGetPresentationTimeStamp(sample),
                                   decodeTimeStamp: .invalid)
    var scaled: CMSampleBuffer?
    guard CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: buffer,
                                                   formatDescription: format, sampleTiming: &timing,
                                                   sampleBufferOut: &scaled) == noErr,
          let scaled else { throw Self.error(4) }
    return scaled
  }

  private func render(_ source: CVPixelBuffer, into target: CVPixelBuffer,
                      cancelled: () -> Bool) throws {
    guard CVPixelBufferLockBaseAddress(source, .readOnly) == kCVReturnSuccess else { throw Self.error(3) }
    defer { CVPixelBufferUnlockBaseAddress(source, .readOnly) }
    guard CVPixelBufferLockBaseAddress(target, []) == kCVReturnSuccess else { throw Self.error(2) }
    defer { CVPixelBufferUnlockBaseAddress(target, []) }

    guard let src = CVPixelBufferGetBaseAddress(source)?.assumingMemoryBound(to: UInt8.self),
          let dst = CVPixelBufferGetBaseAddress(target)?.assumingMemoryBound(to: UInt8.self)
    else { throw Self.error(3) }
    let sourceRow = CVPixelBufferGetBytesPerRow(source)
    let targetRow = CVPixelBufferGetBytesPerRow(target)
    let width = CVPixelBufferGetWidth(source), height = CVPixelBufferGetHeight(source)
    let side = Self.side, halo = Self.halo, step = side - 2 * halo
    let plane = side * side
    let pixels = input.dataPointer.assumingMemoryBound(to: Float.self)

    for y in stride(from: 0, to: height, by: step) {
      let tileY = max(0, min(y - halo, height - side))
      for x in stride(from: 0, to: width, by: step) {
        if cancelled() { throw CancellationError() }
        let tileX = max(0, min(x - halo, width - side))
        let rows = min(side, height - tileY), columns = min(side, width - tileX)
        if rows != side || columns != side { pixels.update(repeating: 0, count: 3 * plane) }
        for row in 0..<rows {
          let srcRow = src + (tileY + row) * sourceRow + 4 * tileX
          let inputRow = pixels + row * side
          for column in 0..<columns {
            let i = 4 * column
            inputRow[column] = Float(srcRow[i + 2]) / 255
            inputRow[plane + column] = Float(srcRow[i + 1]) / 255
            inputRow[2 * plane + column] = Float(srcRow[i]) / 255
          }
        }
        let prediction = try model.prediction(from: features)
        guard let output = prediction.featureValue(for: "upscaled")?.multiArrayValue,
              output.dataType == .float32, output.shape.map(\.intValue) == [1, 3, side * 2, side * 2]
        else { throw Self.error(5) }
        let strides = output.strides.map(\.intValue)
        let values = output.dataPointer.assumingMemoryBound(to: Float.self)
        for row in 0..<(2 * min(step, height - y)) {
          let out = dst + (2 * y + row) * targetRow + 8 * x
          let channel = values + (2 * (y - tileY) + row) * strides[2]
          for column in 0..<(2 * min(step, width - x)) {
            let v = channel + (2 * (x - tileX) + column) * strides[3]
            out[4 * column] = Self.byte(v[2 * strides[1]])
            out[4 * column + 1] = Self.byte(v[strides[1]])
            out[4 * column + 2] = Self.byte(v[0])
            out[4 * column + 3] = 255
          }
        }
      }
    }
  }

  private static func byte(_ value: Float) -> UInt8 {
    UInt8((min(1, max(0, value)) * 255).rounded())
  }

  private static func error(_ code: Int) -> NSError {
    NSError(domain: "HaynQuickSRNet", code: code)
  }
}
