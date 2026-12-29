import Accelerate
import AVFoundation
import CoreMedia
import CoreML
import Flutter
import Foundation
import os
import UIKit
import UniformTypeIdentifiers

// ─────────────────────────────────────────────────────────────────────────────
// MusicRemoverNative — on-device music removal (TIGER-DnR music branch, 1.4M).
//
// Pipeline (constant low RAM, streams any duration without loading full PCM):
//   AVAssetReader (44.1 kHz mono Float32) -> rolling chunk buffer (130,560 samples,
//   50% Hann overlap-add, hop 65,536) -> Accelerate vDSP STFT (n_fft=2048, hop=512)
//   -> CoreML FP16 (Encoder + 1-Step Separator x8 + Decoder; 100% ANE) -> vDSP iSTFT
//   -> clean = mix - strength * music -> AVAssetWriter (AAC 192 kbps .m4a).
//
// Preserves speech, sound effects (SFX), and ambient sound while removing music.
// ─────────────────────────────────────────────────────────────────────────────

enum MusicRemoverError: LocalizedError {
  case modelsMissing(String)
  case noAudioTrack
  case readerFailed(String)
  case writerFailed(String)
  case cancelled
  case inferenceFailed(String)

  var errorDescription: String? {
    switch self {
    case .modelsMissing(let msg): return "Music removal models missing: \(msg)"
    case .noAudioTrack: return "Input file has no readable audio track"
    case .readerFailed(let msg): return "Audio decode failed: \(msg)"
    case .writerFailed(let msg): return "Audio encode failed: \(msg)"
    case .cancelled: return "Cancelled"
    case .inferenceFailed(let msg): return "Inference failed: \(msg)"
    }
  }

  /// The channel's code (N3): "source" when AVFoundation could not read the
  /// input, which FFmpeg's PCM may still serve; the model, inference and
  /// writer are "process", never retried.
  var code: String {
    switch self {
    case .noAudioTrack, .readerFailed: return "source"
    case .cancelled: return "cancelled"
    case .modelsMissing, .writerFailed, .inferenceFailed: return "process"
    }
  }
}

/// Exact Accelerate/vDSP STFT and iSTFT matching PyTorch:
/// `torch.stft(..., n_fft=2048, hop_length=512, window=torch.hann_window(2048), center=True)`.
final class TigerStftProcessor {
  static let sampleRate: Int = 44_100
  static let nFFT: Int = 2048
  static let halfFFT: Int = 1024
  static let nFreq: Int = 1025
  static let stftHop: Int = 512
  static let nFrames: Int = 256
  static let chunkSamples: Int = (nFrames - 1) * stftHop  // 130,560 (~2.9605 s)
  static let hopSamples: Int = 128 * stftHop              //  65,536 (~1.4861 s)

  private let log2n: vDSP_Length = 11
  private let fftSetup: FFTSetup
  private let hannWindow: [Float]
  private let paddedLen: Int = chunkSamples + nFFT        // 132,608

  // Scratch buffers reused per chunk to avoid allocations.
  private var padded: [Float]
  private var frameBuf: [Float]
  private var splitReal: [Float]
  private var splitImag: [Float]
  private var istftAcc: [Float]
  private var istftWinSq: [Float]

  init() {
    guard let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else {
      fatalError("Failed to create vDSP FFT setup")
    }
    self.fftSetup = setup

    // Periodic Hann window matching torch.hann_window(2048, periodic=True).
    var w = [Float](repeating: 0, count: Self.nFFT)
    let twoPiOverN = 2.0 * Float.pi / Float(Self.nFFT)
    for n in 0..<Self.nFFT {
      w[n] = 0.5 * (1.0 - cosf(twoPiOverN * Float(n)))
    }
    self.hannWindow = w

    self.padded = [Float](repeating: 0, count: paddedLen)
    self.frameBuf = [Float](repeating: 0, count: Self.nFFT)
    self.splitReal = [Float](repeating: 0, count: Self.halfFFT)
    self.splitImag = [Float](repeating: 0, count: Self.halfFFT)
    self.istftAcc = [Float](repeating: 0, count: paddedLen)

    // Precompute overlap-add squared-window envelope for exact iSTFT normalization.
    var wSq = [Float](repeating: 0, count: paddedLen)
    for t in 0..<Self.nFrames {
      let base = t * Self.stftHop
      for n in 0..<Self.nFFT {
        wSq[base + n] += w[n] * w[n]
      }
    }
    self.istftWinSq = wSq
  }

  deinit {
    vDSP_destroy_fftsetup(fftSetup)
  }

  /// Computes STFT of `chunk` (length `chunkSamples`) into `specRI` layout `[1, 2, 1025, 256]`.
  func stft(chunk: [Float], into specRI: UnsafeMutablePointer<Float>) {
    precondition(chunk.count == Self.chunkSamples)
    let pad = Self.halfFFT
    // Reflect-pad left and right by 1024 samples (matches torch.stft center=True).
    for i in 0..<pad {
      padded[i] = chunk[pad - i]
    }
    chunk.withUnsafeBufferPointer { src in
      padded.withUnsafeMutableBufferPointer { dst in
        dst.baseAddress!.advanced(by: pad).update(from: src.baseAddress!, count: Self.chunkSamples)
      }
    }
    for i in 0..<pad {
      padded[pad + Self.chunkSamples + i] = chunk[Self.chunkSamples - 2 - i]
    }

    let planeStride = Self.nFreq * Self.nFrames
    let realBase = specRI
    let imagBase = specRI.advanced(by: planeStride)
    let scale: Float = 0.5  // vDSP_fft_zrip returns 2x the unnormalized DFT.

    padded.withUnsafeBufferPointer { padPtr in
      hannWindow.withUnsafeBufferPointer { winPtr in
        frameBuf.withUnsafeMutableBufferPointer { frmPtr in
          splitReal.withUnsafeMutableBufferPointer { srPtr in
            splitImag.withUnsafeMutableBufferPointer { siPtr in
              var split = DSPSplitComplex(realp: srPtr.baseAddress!, imagp: siPtr.baseAddress!)
              for t in 0..<Self.nFrames {
                let offset = t * Self.stftHop
                vDSP_vmul(
                  padPtr.baseAddress!.advanced(by: offset), 1,
                  winPtr.baseAddress!, 1,
                  frmPtr.baseAddress!, 1,
                  vDSP_Length(Self.nFFT)
                )
                frmPtr.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: Self.halfFFT) {
                  vDSP_ctoz($0, 2, &split, 1, vDSP_Length(Self.halfFFT))
                }
                vDSP_fft_zrip(fftSetup, &split, 1, log2n, FFTDirection(kFFTDirection_Forward))

                // DC (k = 0) and Nyquist (k = 1024) are packed in realp[0] and imagp[0].
                realBase[t] = srPtr[0] * scale
                imagBase[t] = 0
                realBase[Self.halfFFT * Self.nFrames + t] = siPtr[0] * scale
                imagBase[Self.halfFFT * Self.nFrames + t] = 0

                for k in 1..<Self.halfFFT {
                  let idx = k * Self.nFrames + t
                  realBase[idx] = srPtr[k] * scale
                  imagBase[idx] = siPtr[k] * scale
                }
              }
            }
          }
        }
      }
    }
  }

  /// Applies complex mask `maskRI` to `specRI` (`est = spec * mask`) and runs iSTFT -> `out` (`chunkSamples`).
  func applyMaskAndIstft(
    specRI: UnsafePointer<Float>,
    maskRI: UnsafePointer<Float>,
    into out: inout [Float]
  ) {
    if out.count != Self.chunkSamples {
      out = [Float](repeating: 0, count: Self.chunkSamples)
    }
    istftAcc.withUnsafeMutableBufferPointer { buf in
      vDSP_vclr(buf.baseAddress!, 1, vDSP_Length(paddedLen))
    }

    let planeStride = Self.nFreq * Self.nFrames
    let sReal = specRI
    let sImag = specRI.advanced(by: planeStride)
    let mReal = maskRI
    let mImag = maskRI.advanced(by: planeStride)
    var invScale: Float = 1.0 / Float(Self.nFFT)

    hannWindow.withUnsafeBufferPointer { winPtr in
      frameBuf.withUnsafeMutableBufferPointer { frmPtr in
        splitReal.withUnsafeMutableBufferPointer { srPtr in
          splitImag.withUnsafeMutableBufferPointer { siPtr in
            istftAcc.withUnsafeMutableBufferPointer { accPtr in
              var split = DSPSplitComplex(realp: srPtr.baseAddress!, imagp: siPtr.baseAddress!)
              for t in 0..<Self.nFrames {
                // Complex multiply: (sr + j*si) * (mr + j*mi)
                // DC (k = 0) and Nyquist (k = 1024) have zero imaginary part for real signals.
                srPtr[0] = sReal[t] * mReal[t] - sImag[t] * mImag[t]
                let nyqIdx = Self.halfFFT * Self.nFrames + t
                siPtr[0] = sReal[nyqIdx] * mReal[nyqIdx] - sImag[nyqIdx] * mImag[nyqIdx]

                for k in 1..<Self.halfFFT {
                  let idx = k * Self.nFrames + t
                  let sr = sReal[idx]
                  let si = sImag[idx]
                  let mr = mReal[idx]
                  let mi = mImag[idx]
                  srPtr[k] = sr * mr - si * mi
                  siPtr[k] = sr * mi + si * mr
                }

                vDSP_fft_zrip(fftSetup, &split, 1, log2n, FFTDirection(kFFTDirection_Inverse))
                frmPtr.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: Self.halfFFT) {
                  vDSP_ztoc(&split, 1, $0, 2, vDSP_Length(Self.halfFFT))
                }
                vDSP_vsmul(frmPtr.baseAddress!, 1, &invScale, frmPtr.baseAddress!, 1, vDSP_Length(Self.nFFT))
                vDSP_vmul(frmPtr.baseAddress!, 1, winPtr.baseAddress!, 1, frmPtr.baseAddress!, 1, vDSP_Length(Self.nFFT))

                let dst = accPtr.baseAddress!.advanced(by: t * Self.stftHop)
                vDSP_vadd(dst, 1, frmPtr.baseAddress!, 1, dst, 1, vDSP_Length(Self.nFFT))
              }
            }
          }
        }
      }
    }

    // Trim reflect padding and normalize by sum of squared windows.
    let pad = Self.halfFFT
    for i in 0..<Self.chunkSamples {
      let denom = max(istftWinSq[pad + i], 1e-8)
      out[i] = istftAcc[pad + i] / denom
    }
  }
}

/// CoreML TIGER-DnR (music branch) engine targeting Apple Neural Engine (ANE).
final class TigerCoreMLEngine {
  private let enc: MLModel
  private let sep: MLModel
  private let dec: MLModel
  private let stft = TigerStftProcessor()

  private let specArray: MLMultiArray
  private let flagFirst: MLMultiArray
  private let flagNext: MLMultiArray
  private var musicScratch = [Float](repeating: 0, count: TigerStftProcessor.chunkSamples)

  init(modelsDirectory: URL) throws {
    let config = MLModelConfiguration()
    config.computeUnits = .all

    func load(_ name: String) throws -> MLModel {
      let url = modelsDirectory.appendingPathComponent("\(name).mlmodelc")
      guard FileManager.default.fileExists(atPath: url.path) else {
        throw MusicRemoverError.modelsMissing(url.path)
      }
      return try MLModel(contentsOf: url, configuration: config)
    }

    self.enc = try load("tiger_enc_T256")
    self.sep = try load("tiger_sep_step_T256")
    self.dec = try load("tiger_dec_T256")

    self.specArray = try MLMultiArray(
      shape: [1, 2, NSNumber(value: TigerStftProcessor.nFreq), NSNumber(value: TigerStftProcessor.nFrames)],
      dataType: .float32
    )
    self.flagFirst = try MLMultiArray(shape: [1], dataType: .float32)
    self.flagFirst[0] = 1.0
    self.flagNext = try MLMultiArray(shape: [1], dataType: .float32)
    self.flagNext[0] = 0.0
  }

  /// Processes one 130,560-sample mono 44.1 kHz chunk and returns `clean = chunk - strength * music`.
  func removeMusicChunk(_ chunk: [Float], strength: Float) throws -> [Float] {
    let specPtr = specArray.dataPointer.assumingMemoryBound(to: Float.self)
    stft.stft(chunk: chunk, into: specPtr)

    let encOut = try enc.prediction(from: MLDictionaryFeatureProvider(dictionary: [
      "spec_ri": MLFeatureValue(multiArray: specArray),
    ]))
    guard let x0 = encOut.featureValue(for: "x0")?.multiArrayValue else {
      throw MusicRemoverError.inferenceFailed("Missing encoder output x0")
    }

    var x = x0
    for iter in 0..<8 {
      let sepOut = try sep.prediction(from: MLDictionaryFeatureProvider(dictionary: [
        "x": MLFeatureValue(multiArray: x),
        "mixture": MLFeatureValue(multiArray: x0),
        "is_first": MLFeatureValue(multiArray: iter == 0 ? flagFirst : flagNext),
      ]))
      guard let nextX = sepOut.featureValue(for: "x_out")?.multiArrayValue else {
        throw MusicRemoverError.inferenceFailed("Missing separator output x_out at iter \(iter)")
      }
      x = nextX
    }

    let decOut = try dec.prediction(from: MLDictionaryFeatureProvider(dictionary: [
      "sep": MLFeatureValue(multiArray: x),
    ]))
    guard let maskArray = decOut.featureValue(for: "music_mask_ri")?.multiArrayValue else {
      throw MusicRemoverError.inferenceFailed("Missing decoder output music_mask_ri")
    }

    let maskPtr = maskArray.dataPointer.assumingMemoryBound(to: Float.self)
    stft.applyMaskAndIstft(specRI: specPtr, maskRI: maskPtr, into: &musicScratch)

    // clean = chunk - strength * music (using vDSP for vector speed).
    var clean = [Float](repeating: 0, count: TigerStftProcessor.chunkSamples)
    var negAlpha = -max(0.0, min(1.0, strength))
    chunk.withUnsafeBufferPointer { cPtr in
      musicScratch.withUnsafeBufferPointer { mPtr in
        clean.withUnsafeMutableBufferPointer { outPtr in
          vDSP_vsma(
            mPtr.baseAddress!, 1,
            &negAlpha,
            cPtr.baseAddress!, 1,
            outPtr.baseAddress!, 1,
            vDSP_Length(TigerStftProcessor.chunkSamples)
          )
        }
      }
    }
    return clean
  }
}

/// Manages active music removal jobs, streaming decode/encode, progress, cancellation, and thermal pacing.
final class MusicRemoverNative: NSObject {
  static let shared = MusicRemoverNative()

  private let queue = DispatchQueue(label: "app.naqaa.hayn.music_removal", qos: .userInitiated)
  private let stateLock = NSLock()
  private var progressMap: [String: Double] = [:]
  private var cancelledIds: Set<String> = []
  private var cachedEngine: TigerCoreMLEngine?
  /// Ends a job that waits for the engine; a cancel takes it (VID-53).
  private var waiting: [String: () -> Void] = [:]
  private static let log = Logger(subsystem: "app.naqaa.hayn", category: "models")

  // Document picker callback retained only while picker is presented.
  private var pendingPickerResult: FlutterResult?

  static func modelsDirectoryURL() -> URL? {
    if let url = Bundle.main.url(forResource: "tiger_dnr", withExtension: nil, subdirectory: "Models") {
      return url
    }
    if let res = Bundle.main.resourceURL {
      let candidate = res.appendingPathComponent("Models/tiger_dnr")
      if FileManager.default.fileExists(atPath: candidate.path) {
        return candidate
      }
    }
    return nil
  }

  func capabilities() -> [String: Any] {
    let available = Self.modelsDirectoryURL() != nil
    return [
      "available": available,
      "model": "TIGER-DnR (music branch, 1.4M)",
      "accelerator": "CoreML (Apple Neural Engine)",
      "sampleRate": TigerStftProcessor.sampleRate,
      "chunkSamples": TigerStftProcessor.chunkSamples,
      "hopSamples": TigerStftProcessor.hopSamples,
    ]
  }

  func progress(for id: String) -> Double {
    stateLock.lock()
    defer { stateLock.unlock() }
    return progressMap[id] ?? 0.0
  }

  /// A job that still waits for the engine ends now, before it opened a file;
  /// the load goes on for the next one. A running one ends after its chunk.
  func cancel(id: String) {
    stateLock.lock()
    let end = waiting.removeValue(forKey: id)
    if end == nil { cancelledIds.insert(id) }
    stateLock.unlock()
    end?()
  }

  /// iOS builds a model for the Neural Engine the first time an installed
  /// copy of the app loads it (14 s for the music model on an iPhone 13 Pro)
  /// and keeps the result. Done once here after an install or an update of
  /// the app or iOS, so no tool makes the user wait for it (VID-53).
  func prepareModels() {
    guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
    else { return }
    // Beside what iOS built: if the system empties Caches, both go.
    let stamp = caches.appendingPathComponent("hayn-models-prepared")
    let copy = Bundle.main.bundlePath + "\n" + ProcessInfo.processInfo.operatingSystemVersionString
    if (try? String(contentsOf: stamp, encoding: .utf8)) == copy { return }
    queue.async(qos: .utility, flags: .enforceQoS) {
      do {
        try autoreleasepool {
          try UpscaleNative.shared.hold()
          defer { UpscaleNative.shared.release() }
          _ = try QuickSRNetVideo.loadModel()
          guard let dir = Self.modelsDirectoryURL() else {
            throw MusicRemoverError.modelsMissing("Models/tiger_dnr not bundled")
          }
          _ = try TigerCoreMLEngine(modelsDirectory: dir)
        }
        try copy.write(to: stamp, atomically: true, encoding: .utf8)
      } catch {
        // The tools load their models themselves; the next launch tries again.
        Self.log.error("models not prepared: \(String(describing: error), privacy: .public)")
      }
    }
  }

  private func isCancelled(_ id: String) -> Bool {
    stateLock.lock()
    defer { stateLock.unlock() }
    return cancelledIds.contains(id)
  }

  private func setProgress(_ id: String, _ value: Double) {
    stateLock.lock()
    progressMap[id] = max(0.0, min(1.0, value))
    stateLock.unlock()
  }

  private func clearState(_ id: String) {
    stateLock.lock()
    progressMap.removeValue(forKey: id)
    cancelledIds.remove(id)
    stateLock.unlock()
  }

  private func getOrLoadEngine() throws -> TigerCoreMLEngine {
    if let existing = cachedEngine { return existing }
    guard let dir = Self.modelsDirectoryURL() else {
      throw MusicRemoverError.modelsMissing("Models/tiger_dnr not bundled")
    }
    let eng = try TigerCoreMLEngine(modelsDirectory: dir)
    cachedEngine = eng
    return eng
  }

  /// Streams `inputPath` (video or audio) -> removes music -> writes clean mono 44.1 kHz AAC `.m4a` to `outputAudioPath`.
  func start(
    id: String,
    inputPath: String,
    outputAudioPath: String,
    strength: Double,
    completion: @escaping (_ result: [String: Any]?, _ code: String?, _ message: String?) -> Void
  ) {
    setProgress(id, 0.0)
    stateLock.lock()
    waiting[id] = { [weak self] in
      self?.clearState(id)
      DispatchQueue.main.async { completion(nil, "cancelled", "cancelled") }
    }
    stateLock.unlock()
    queue.async { [weak self] in
      guard let self = self else { return }
      let t0 = CFAbsoluteTimeGetCurrent()
      let engine = Result { try self.getOrLoadEngine() }
      self.stateLock.lock()
      let owned = self.waiting.removeValue(forKey: id) != nil
      self.stateLock.unlock()
      guard owned else { return }  // cancelled while it waited
      do {
        let stats = try self.processStreaming(
          engine: engine.get(),
          loadTime: UInt64((CFAbsoluteTimeGetCurrent() - t0) * 1_000_000_000),
          id: id,
          inputPath: inputPath,
          outputAudioPath: outputAudioPath,
          strength: Float(max(0.0, min(1.0, strength)))
        )
        let elapsedMs = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
        var result = stats
        result["elapsedMs"] = elapsedMs
        self.clearState(id)
        DispatchQueue.main.async { completion(result, nil, nil) }
      } catch {
        try? FileManager.default.removeItem(atPath: outputAudioPath)
        self.clearState(id)
        // Not a MusicRemoverError (an AVAssetWriter or Core ML error): the
        // destination or the model, so no source fallback.
        let code = (error as? MusicRemoverError)?.code ?? "process"
        let message = code == "cancelled" ? "cancelled" : error.localizedDescription
        DispatchQueue.main.async { completion(nil, code, message) }
      }
    }
  }

  private func processStreaming(
    engine: TigerCoreMLEngine,
    loadTime: UInt64,
    id: String,
    inputPath: String,
    outputAudioPath: String,
    strength: Float
  ) throws -> [String: Any] {
    let clock = { DispatchTime.now().uptimeNanoseconds }
    var readTime: UInt64 = 0
    var inferenceTime: UInt64 = 0
    var writeTime: UInt64 = 0
    let inputURL = URL(fileURLWithPath: inputPath)
    let outputURL = URL(fileURLWithPath: outputAudioPath)
    try? FileManager.default.removeItem(at: outputURL)

    let asset = AVURLAsset(url: inputURL)
    let audioTracks = asset.tracks(withMediaType: .audio)
    guard let audioTrack = audioTracks.first else {
      throw MusicRemoverError.noAudioTrack
    }
    let trackEnd = CMTimeGetSeconds(CMTimeRangeGetEnd(audioTrack.timeRange))
    let durationSec = trackEnd.isFinite && trackEnd > 0 ? trackEnd : 0
    let estimatedTotalSamples = max(Int(durationSec * Double(TigerStftProcessor.sampleRate)), 1)

    // Streaming reader: downmixes any channel layout to mono 44.1 kHz Float32 on the fly.
    let reader: AVAssetReader
    do {
      reader = try AVAssetReader(asset: asset)
    } catch {
      throw MusicRemoverError.readerFailed(error.localizedDescription)
    }
    let readerSettings: [String: Any] = [
      AVFormatIDKey: kAudioFormatLinearPCM,
      AVSampleRateKey: TigerStftProcessor.sampleRate,
      AVNumberOfChannelsKey: 1,
      AVLinearPCMBitDepthKey: 32,
      AVLinearPCMIsFloatKey: true,
      AVLinearPCMIsNonInterleaved: false,
      AVLinearPCMIsBigEndianKey: false,
    ]
    let readerOutput = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: readerSettings)
    readerOutput.alwaysCopiesSampleData = false
    guard reader.canAdd(readerOutput) else {
      throw MusicRemoverError.readerFailed("Cannot add audio reader output")
    }
    reader.add(readerOutput)
    guard reader.startReading() else {
      throw MusicRemoverError.readerFailed(reader.error?.localizedDescription ?? "startReading failed")
    }

    // Streaming writer: encodes cleaned mono 44.1 kHz PCM directly to AAC .m4a (single encode).
    let writer = try AVAssetWriter(outputURL: outputURL, fileType: .m4a)
    let writerSettings: [String: Any] = [
      AVFormatIDKey: kAudioFormatMPEG4AAC,
      AVSampleRateKey: TigerStftProcessor.sampleRate,
      AVNumberOfChannelsKey: 1,
      AVEncoderBitRateKey: 192_000,
    ]
    let writerInput = AVAssetWriterInput(mediaType: .audio, outputSettings: writerSettings)
    writerInput.expectsMediaDataInRealTime = false
    guard writer.canAdd(writerInput) else {
      throw MusicRemoverError.writerFailed("Cannot add audio writer input")
    }
    writer.add(writerInput)
    guard writer.startWriting() else {
      throw MusicRemoverError.writerFailed(writer.error?.localizedDescription ?? "startWriting failed")
    }
    writer.startSession(atSourceTime: .zero)

    var asbd = AudioStreamBasicDescription(
      mSampleRate: Float64(TigerStftProcessor.sampleRate),
      mFormatID: kAudioFormatLinearPCM,
      mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
      mBytesPerPacket: 4,
      mFramesPerPacket: 1,
      mBytesPerFrame: 4,
      mChannelsPerFrame: 1,
      mBitsPerChannel: 32,
      mReserved: 0
    )
    var formatDesc: CMAudioFormatDescription?
    CMAudioFormatDescriptionCreate(
      allocator: kCFAllocatorDefault,
      asbd: &asbd,
      layoutSize: 0,
      layout: nil,
      magicCookieSize: 0,
      magicCookie: nil,
      extensions: nil,
      formatDescriptionOut: &formatDesc
    )
    guard let pcmFormatDesc = formatDesc else {
      throw MusicRemoverError.writerFailed("Could not create PCM format description")
    }

    let chunkSize = TigerStftProcessor.chunkSamples  // 130,560
    let hopSize = TigerStftProcessor.hopSamples      //  65,536
    let leftPad = chunkSize / 2                      //  65,280

    // Hann overlap-add window for click-free 50% stitching.
    var olaWin = [Float](repeating: 0, count: chunkSize)
    let denom = Float(chunkSize - 1)
    for i in 0..<chunkSize {
      olaWin[i] = 0.5 * (1.0 - cosf(2.0 * Float.pi * Float(i) / denom))
    }

    // Rolling input + output overlap-add buffers (constant O(chunkSize) memory!).
    var inBuf: [Float] = []
    inBuf.reserveCapacity(chunkSize * 2)
    var outAcc = [Float](repeating: 0, count: chunkSize * 2)
    var outW = [Float](repeating: 0, count: chunkSize * 2)
    var outAccStart: Int64 = 0     // global padded sample index corresponding to outAcc[0]
    var nextChunkStart: Int64 = 0  // global padded sample index of next chunk to process
    var inBufStart: Int64 = 0      // global padded sample index corresponding to inBuf[0]
    var totalRealSamples: Int64 = 0
    var writtenSamples: Int64 = 0
    var chunksProcessed = 0
    var leftPadInserted = false
    var eof = false

    func appendSamplesToWriter(_ samples: [Float], count: Int) throws {
      if count <= 0 { return }
      var offset = 0
      let maxFramesPerBuf = 16_384
      while offset < count {
        if isCancelled(id) { throw MusicRemoverError.cancelled }
        while !writerInput.isReadyForMoreMediaData {
          if isCancelled(id) { throw MusicRemoverError.cancelled }
          Thread.sleep(forTimeInterval: 0.002)
        }
        let n = min(maxFramesPerBuf, count - offset)
        let byteCount = n * MemoryLayout<Float>.size
        var blockBuf: CMBlockBuffer?
        let status = CMBlockBufferCreateWithMemoryBlock(
          allocator: kCFAllocatorDefault,
          memoryBlock: nil,
          blockLength: byteCount,
          blockAllocator: kCFAllocatorDefault,
          customBlockSource: nil,
          offsetToData: 0,
          dataLength: byteCount,
          flags: 0,
          blockBufferOut: &blockBuf
        )
        guard status == kCMBlockBufferNoErr, let bb = blockBuf else {
          throw MusicRemoverError.writerFailed("CMBlockBuffer allocation failed")
        }
        samples.withUnsafeBytes { raw in
          let src = raw.baseAddress!.advanced(by: offset * MemoryLayout<Float>.size)
          CMBlockBufferReplaceDataBytes(with: src, blockBuffer: bb, offsetIntoDestination: 0, dataLength: byteCount)
        }
        var sampleBuf: CMSampleBuffer?
        let pts = CMTime(value: writtenSamples, timescale: CMTimeScale(TigerStftProcessor.sampleRate))
        let sStatus = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
          allocator: kCFAllocatorDefault,
          dataBuffer: bb,
          formatDescription: pcmFormatDesc,
          sampleCount: n,
          presentationTimeStamp: pts,
          packetDescriptions: nil,
          sampleBufferOut: &sampleBuf
        )
        guard sStatus == noErr, let sb = sampleBuf else {
          throw MusicRemoverError.writerFailed("CMSampleBuffer creation failed")
        }
        if !writerInput.append(sb) {
          throw MusicRemoverError.writerFailed(writer.error?.localizedDescription ?? "append failed")
        }
        writtenSamples += Int64(n)
        offset += n
      }
    }

    func flushFinalized(upToGlobalPadded targetGlobal: Int64) throws {
      // Valid real audio lives in padded indices [leftPad, leftPad + totalRealSamples).
      let flushEnd = min(targetGlobal, Int64(leftPad) + (eof ? totalRealSamples : Int64.max / 2))
      if flushEnd <= outAccStart { return }
      let count = Int(flushEnd - outAccStart)
      var emit = [Float]()
      emit.reserveCapacity(count)
      for i in 0..<count {
        let g = outAccStart + Int64(i)
        if g >= Int64(leftPad) && (!eof || g < Int64(leftPad) + totalRealSamples) {
          let w = max(outW[i], 1e-8)
          let val = max(-1.0, min(1.0, outAcc[i] / w))
          emit.append(val)
        }
      }
      if !emit.isEmpty {
        let writeStart = clock()
        try appendSamplesToWriter(emit, count: emit.count)
        writeTime += clock() - writeStart
      }
      // Shift rolling accumulators left by `count`.
      let remaining = outAcc.count - count
      if remaining > 0 {
        for i in 0..<remaining {
          outAcc[i] = outAcc[i + count]
          outW[i] = outW[i + count]
        }
        for i in remaining..<outAcc.count {
          outAcc[i] = 0
          outW[i] = 0
        }
      } else {
        for i in 0..<outAcc.count {
          outAcc[i] = 0
          outW[i] = 0
        }
      }
      outAccStart += Int64(count)
    }

    func readMoreFromReader(minNeededInBuf: Int) {
      while !eof && inBuf.count < minNeededInBuf {
        guard let sampleBuf = readerOutput.copyNextSampleBuffer() else {
          eof = true
          break
        }
        if let block = CMSampleBufferGetDataBuffer(sampleBuf) {
          var lengthAtOffset = 0
          var totalLength = 0
          var dataPtr: UnsafeMutablePointer<Int8>?
          if CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: &lengthAtOffset, totalLengthOut: &totalLength, dataPointerOut: &dataPtr) == kCMBlockBufferNoErr,
             let ptr = dataPtr, totalLength > 0 {
            let count = totalLength / MemoryLayout<Float>.size
            let fPtr = UnsafeRawPointer(ptr).bindMemory(to: Float.self, capacity: count)
            if !leftPadInserted {
              // Insert left reflect padding once we have initial real samples.
              let firstSlice = Array(UnsafeBufferPointer(start: fPtr, count: count))
              var padSlice = [Float](repeating: 0, count: leftPad)
              if !firstSlice.isEmpty {
                for i in 0..<leftPad {
                  let srcIdx = min(leftPad - i, firstSlice.count - 1)
                  padSlice[i] = firstSlice[max(0, srcIdx)]
                }
              }
              inBuf.append(contentsOf: padSlice)
              inBuf.append(contentsOf: firstSlice)
              totalRealSamples += Int64(count)
              leftPadInserted = true
            } else {
              inBuf.append(contentsOf: UnsafeBufferPointer(start: fPtr, count: count))
              totalRealSamples += Int64(count)
            }
          }
        }
        CMSampleBufferInvalidate(sampleBuf)
      }

      if eof {
        if !leftPadInserted {
          inBuf.append(contentsOf: [Float](repeating: 0, count: leftPad))
          leftPadInserted = true
        }
        let paddedEndNeeded = Int64(leftPad) + totalRealSamples + Int64(chunkSize)
        let curEnd = inBufStart + Int64(inBuf.count)
        if curEnd < paddedEndNeeded {
          let extra = Int(paddedEndNeeded - curEnd)
          // Reflect-pad tail with last available samples (or silence if tiny clip).
          let avail = inBuf.count
          var tail = [Float](repeating: 0, count: extra)
          if avail > 1 {
            for i in 0..<extra {
              let idx = max(0, avail - 2 - (i % max(1, avail - 1)))
              tail[i] = inBuf[idx]
            }
          }
          inBuf.append(contentsOf: tail)
        }
      }
    }

    // Main streaming chunk loop.
    while true {
      if isCancelled(id) {
        reader.cancelReading()
        writer.cancelWriting()
        throw MusicRemoverError.cancelled
      }

      let offsetInBuf = Int(nextChunkStart - inBufStart)
      let readStart = clock()
      readMoreFromReader(minNeededInBuf: offsetInBuf + chunkSize)
      readTime += clock() - readStart
      // A reader that failed returns no more buffers, as at the end: without
      // this the audio stopped there and was reported done (N3).
      if reader.status == .failed {
        writer.cancelWriting()
        throw MusicRemoverError.readerFailed(reader.error?.localizedDescription ?? "reading failed")
      }

      if eof && nextChunkStart >= Int64(leftPad) + totalRealSamples {
        break
      }
      if offsetInBuf + chunkSize > inBuf.count {
        break
      }

      let chunk = Array(inBuf[offsetInBuf..<(offsetInBuf + chunkSize)])
      let inferenceStart = clock()
      let cleanChunk = try engine.removeMusicChunk(chunk, strength: strength)
      inferenceTime += clock() - inferenceStart
      chunksProcessed += 1

      // Overlap-add into rolling output buffer.
      let relStart = Int(nextChunkStart - outAccStart)
      if relStart + chunkSize > outAcc.count {
        let grow = (relStart + chunkSize) - outAcc.count
        outAcc.append(contentsOf: [Float](repeating: 0, count: grow))
        outW.append(contentsOf: [Float](repeating: 0, count: grow))
      }
      for i in 0..<chunkSize {
        let w = olaWin[i]
        outAcc[relStart + i] += cleanChunk[i] * w
        outW[relStart + i] += w
      }

      // Advance hop and flush samples that no future chunk will overlap.
      nextChunkStart += Int64(hopSize)
      try flushFinalized(upToGlobalPadded: nextChunkStart)

      // Drop already-consumed prefix from inBuf to keep RAM constant.
      let dropCount = Int(nextChunkStart - inBufStart)
      if dropCount > 0 && dropCount <= inBuf.count {
        inBuf.removeFirst(dropCount)
        inBufStart += Int64(dropCount)
      }

      let expectedSamples = eof ? totalRealSamples : Int64(estimatedTotalSamples)
      let expectedChunks = max(1, (expectedSamples + Int64(leftPad + hopSize - 1)) / Int64(hopSize))
      setProgress(id, min(0.95, Double(chunksProcessed) / Double(expectedChunks)))

      // Thermal pacing for long clips to prevent device overheating.
      switch ProcessInfo.processInfo.thermalState {
      case .serious:
        Thread.sleep(forTimeInterval: 0.025)
      case .critical:
        Thread.sleep(forTimeInterval: 0.080)
      default:
        break
      }
    }

    // Flush remaining tail samples.
    try flushFinalized(upToGlobalPadded: Int64(leftPad) + totalRealSamples)

    let finishStart = clock()
    writerInput.markAsFinished()
    let finishSem = DispatchSemaphore(value: 0)
    writer.finishWriting { finishSem.signal() }
    finishSem.wait()
    writeTime += clock() - finishStart

    if writer.status != .completed {
      throw MusicRemoverError.writerFailed(writer.error?.localizedDescription ?? "finishWriting failed")
    }
    setProgress(id, 1.0)
    return [
      "outputPath": outputAudioPath,
      "sampleRate": TigerStftProcessor.sampleRate,
      "samples": Int(writtenSamples),
      "chunks": chunksProcessed,
      "accelerator": "CoreML (ANE)",
      "timingsMs": [
        "modelLoad": Int(loadTime / 1_000_000),
        "audioRead": Int(readTime / 1_000_000),
        "inference": Int(inferenceTime / 1_000_000),
        "audioWrite": Int(writeTime / 1_000_000),
      ],
    ]
  }

  /// Presents native iOS Files picker filtered to audio documents, returning a temp copy path.
  func pickAudioFile(result: @escaping FlutterResult) {
    DispatchQueue.main.async {
      guard let top = AppDelegate.topViewController() else {
        result(nil)
        return
      }
      self.pendingPickerResult = result
      let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.audio], asCopy: true)
      picker.delegate = self
      picker.allowsMultipleSelection = false
      top.present(picker, animated: true)
    }
  }
}

extension MusicRemoverNative: UIDocumentPickerDelegate {
  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    let callback = pendingPickerResult
    pendingPickerResult = nil
    guard let url = urls.first else {
      callback?(nil)
      return
    }
    // The picker's copy is ours: move it to Caches, where Dart reads it and
    // then deletes it (AUD-19).
    let dstDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
    let safeName = url.lastPathComponent
    let dst = dstDir.appendingPathComponent("hayn_audio_\(UUID().uuidString)_\(safeName)")
    do {
      try FileManager.default.moveItem(at: url, to: dst)
      callback?([
        "path": dst.path,
        "name": safeName,
      ])
    } catch {
      callback?(nil)
    }
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    let callback = pendingPickerResult
    pendingPickerResult = nil
    callback?(nil)
  }
}
