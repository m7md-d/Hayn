import Accelerate
import CoreML
import CoreMedia
import CoreVideo
import Foundation

/// QuickSRNet-Small ×2 on upright SDR pixels, or with `photoModel` the photos'
/// Fallin Soft ×2 (VID-59). Export owns one instance and processes one frame at
/// a time. Four input pixels cover QuickSRNet's receptive field.
final class QuickSRNetVideo {
  private let photoModel: Bool
  private let side: Int
  private let halo: Int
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

  init(width: Int, height: Int, photoModel: Bool) throws {
    self.photoModel = photoModel
    side = photoModel ? UpscaleNative.side : 512
    halo = photoModel ? 48 : 4
    model = try photoModel ? UpscaleNative.loadModel() : Self.loadModel()
    input = try MLMultiArray(shape: [1, 3, NSNumber(value: side), NSNumber(value: side)],
                             dataType: .float32)
    features = try MLDictionaryFeatureProvider(
      dictionary: [photoModel ? "input" : "frame": MLFeatureValue(multiArray: input)])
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
    let plane = side * side
    let pixels = input.dataPointer.assumingMemoryBound(to: Float.self)

    // What a tile starting to own at `at` owns: up to the frame's edge, or
    // short of its window's by the halo.
    func owned(_ at: Int, _ window: Int, _ size: Int) -> Int {
      window + side >= size ? size - at : window + side - halo - at
    }

    var y = 0
    while y < height {
      let tileY = max(0, min(y - halo, height - side))
      let ownedRows = owned(y, tileY, height)
      defer { y += ownedRows }
      var x = 0
      while x < width {
        if cancelled() { throw CancellationError() }
        let tileX = max(0, min(x - halo, width - side))
        let ownedColumns = owned(x, tileX, width)
        defer { x += ownedColumns }
        let rows = min(side, height - tileY), columns = min(side, width - tileX)
        if !photoModel, rows != side || columns != side {
          pixels.update(repeating: 0, count: 3 * plane)
        }
        var full: Float = 255
        for row in 0..<rows {
          let srcRow = src + (tileY + row) * sourceRow + 4 * tileX
          for channel in 0..<3 {
            let inputRow = pixels + channel * plane + row * side
            vDSP_vfltu8(srcRow + 2 - channel, 4, inputRow, 1, vDSP_Length(columns))
            vDSP_vsdiv(inputRow, 1, &full, inputRow, 1, vDSP_Length(columns))
          }
        }
        if photoModel { mirror(pixels, rows: rows, columns: columns) }
        let prediction = try model.prediction(from: features)
        guard let output = prediction.featureValue(for: photoModel ? "output" : "upscaled")?.multiArrayValue,
              output.dataType == .float32, output.shape.map(\.intValue) == [1, 3, side * 2, side * 2],
              output.strides[3] == 1
        else { throw Self.error(5) }
        let strides = output.strides.map(\.intValue)
        let values = output.dataPointer.assumingMemoryBound(to: Float.self)
        let corner = values + 2 * (y - tileY) * strides[2] + 2 * (x - tileX)
        let wide = 2 * ownedColumns, high = 2 * ownedRows
        var red = Self.image(corner, wide, high, 4 * strides[2])
        var green = Self.image(corner + strides[1], wide, high, 4 * strides[2])
        var blue = Self.image(corner + 2 * strides[1], wide, high, 4 * strides[2])
        var to = Self.image(dst + 2 * y * targetRow + 8 * x, wide, high, targetRow)
        guard vImageConvert_PlanarFToBGRX8888(&blue, &green, &red, 255, &to, Self.maximum,
                                              Self.minimum, Self.flags) == kvImageNoError
        else { throw Self.error(5) }
      }
    }
  }

  /// Fills a tile past a small frame with the frame mirrored: the photos'
  /// model sees far. The tile then starts at the frame's corner.
  private func mirror(_ pixels: UnsafeMutablePointer<Float>, rows: Int, columns: Int) {
    func mirrored(_ at: Int, _ size: Int) -> Int {
      guard size > 1 else { return 0 }
      let period = 2 * (size - 1), at = at % period
      return min(at, period - at)
    }
    for channel in 0..<3 {
      let plane = pixels + channel * side * side
      if columns < side {
        for row in 0..<rows {
          let line = plane + row * side
          for column in columns..<side { line[column] = line[mirrored(column, columns)] }
        }
      }
      for row in rows..<side {
        (plane + row * side).update(from: plane + mirrored(row, rows) * side, count: side)
      }
    }
  }

  private static let maximum: [Float] = [1, 1, 1]
  private static let minimum: [Float] = [0, 0, 0]
  // One thread: the encoder and decoder run beside this.
  private static let flags = vImage_Flags(kvImageDoNotTile)

  private static func image(_ data: UnsafeMutableRawPointer, _ width: Int, _ height: Int,
                            _ rowBytes: Int) -> vImage_Buffer {
    vImage_Buffer(data: data, height: vImagePixelCount(height), width: vImagePixelCount(width),
                  rowBytes: rowBytes)
  }

  private static func error(_ code: Int) -> NSError {
    NSError(domain: "HaynQuickSRNet", code: code)
  }
}
