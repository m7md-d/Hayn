import Accelerate
import CoreML
import Flutter
import os

/// Fallin Soft ×2 on Core ML, one fixed tile at a time (docs/28). DarkLib
/// cuts the image into 608×608 RGB tiles with context and joins the 1216×1216
/// results; the system places the FP16 model on the Neural Engine. The model
/// stays loaded for one image and is released after it.
final class UpscaleNative {
  static let shared = UpscaleNative()

  static let side = 608
  private static let log = Logger(subsystem: "app.naqaa.hayn", category: "upscale")
  private let queue = DispatchQueue(label: "hayn.upscale", qos: .userInitiated)
  private var model: MLModel?
  private var input: MLMultiArray?

  func register(with registrar: FlutterPluginRegistrar) {
    FlutterMethodChannel(name: "hayn/upscale", binaryMessenger: registrar.messenger())
      .setMethodCallHandler { [weak self] call, result in
        guard let self else { return }
        switch call.method {
        case "run":
          guard let tile = call.arguments as? FlutterStandardTypedData else {
            result(FlutterError(code: "engine", message: "no tile", details: nil))
            return
          }
          self.queue.async {
            do {
              let out = try self.run(tile.data)
              DispatchQueue.main.async { result(FlutterStandardTypedData(bytes: out)) }
            } catch {
              Self.log.error("upscale tile failed: \(String(describing: error), privacy: .public)")
              DispatchQueue.main.async {
                result(FlutterError(code: "engine", message: "\(error)", details: nil))
              }
            }
          }
        case "release":
          self.release { DispatchQueue.main.async { result(nil) } }
        default:
          result(FlutterMethodNotImplemented)
        }
      }
  }

  /// Loaded now and kept until [release]: while iOS builds another model for
  /// the Neural Engine, a load waits for it (8.5 s measured, VID-53).
  func hold() throws {
    _ = try queue.sync { try loaded() }
  }

  func release(_ done: @escaping () -> Void = {}) {
    queue.async {
      self.model = nil
      self.input = nil
      done()
    }
  }

  private enum Failure: Error {
    case missingModel
    case badTile(Int)
    case badOutput(String)
  }

  /// Also the video upscale's, when the user chose this model for it.
  static func loadModel() throws -> MLModel {
    guard
      let url = Bundle.main.url(
        forResource: "fallin_x2_608", withExtension: "mlmodelc", subdirectory: "Models/fallin")
    else { throw Failure.missingModel }
    let config = MLModelConfiguration()
    config.computeUnits = .all
    return try MLModel(contentsOf: url, configuration: config)
  }

  private func loaded() throws -> (MLModel, MLMultiArray) {
    if let model, let input { return (model, input) }
    let model = try Self.loadModel()
    let input = try MLMultiArray(
      shape: [1, 3, Self.side, Self.side] as [NSNumber], dataType: .float32)
    self.model = model
    self.input = input
    return (model, input)
  }

  /// 608×608 RGB (8-bit, row-major) in, 1216×1216 RGB out.
  private func run(_ tile: Data) throws -> Data {
    let n = Self.side * Self.side
    guard tile.count == n * 3 else { throw Failure.badTile(tile.count) }
    let (model, input) = try loaded()
    let planes = input.dataPointer.assumingMemoryBound(to: Float.self)
    tile.withUnsafeBytes { raw in
      let rgb = raw.bindMemory(to: UInt8.self).baseAddress!
      for c in 0..<3 {
        vDSP_vfltu8(rgb + c, 3, planes + c * n, 1, vDSP_Length(n))
      }
      var scale: Float = 1 / 255
      vDSP_vsmul(planes, 1, &scale, planes, 1, vDSP_Length(n * 3))
    }
    let features = try MLDictionaryFeatureProvider(dictionary: ["input": input])
    let prediction = try model.prediction(from: features)
    guard let out = prediction.featureValue(for: "output")?.multiArrayValue else {
      throw Failure.badOutput("no output")
    }
    let side = Self.side * 2
    let strides = out.strides.map(\.intValue)
    guard out.dataType == .float32, out.shape.map(\.intValue) == [1, 3, side, side],
      strides[3] == 1
    else {
      throw Failure.badOutput("\(out.dataType.rawValue) \(out.shape) \(out.strides)")
    }
    let source = out.dataPointer.assumingMemoryBound(to: Float.self)
    var row = [Float](repeating: 0, count: side)
    var result = Data(count: side * side * 3)
    result.withUnsafeMutableBytes { raw in
      let rgb = raw.bindMemory(to: UInt8.self).baseAddress!
      var low: Float = 0
      var high: Float = 255
      var scale: Float = 255
      for c in 0..<3 {
        for y in 0..<side {
          vDSP_vsmul(source + c * strides[1] + y * strides[2], 1, &scale, &row, 1, vDSP_Length(side))
          vDSP_vclip(row, 1, &low, &high, &row, 1, vDSP_Length(side))
          vDSP_vfixru8(row, 1, rgb + y * side * 3 + c, 3, vDSP_Length(side))
        }
      }
    }
    return result
  }
}
