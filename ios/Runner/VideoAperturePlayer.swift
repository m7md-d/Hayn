import AVFoundation
import Flutter
import UIKit

/// AVPlayerLayer reads a signed vertical clean-aperture offset in the opposite
/// direction from AVAssetImageGenerator on some iOS versions. Render that
/// aperture through AVVideoComposition before handing frames to the layer.
final class VideoAperturePlayer: NSObject, FlutterPlatformViewFactory {
  static let viewType = "hayn/video_aperture"
  private var players: [String: AVPlayer] = [:]

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any]
    if call.method == "prepare", let path = args?["path"] as? String {
      Task { @MainActor in
        do {
          result(try await prepare(path))
        } catch {
          let e = error as NSError
          result(FlutterError(code: "video-playback", message: "\(e.domain):\(e.code)", details: nil))
        }
      }
      return
    }
    guard let id = args?["id"] as? String, let player = players[id] else {
      result(nil)
      return
    }
    switch call.method {
    case "play":
      let session = AVAudioSession.sharedInstance()
      if session.category != .playback && session.category != .playAndRecord {
        try? session.setCategory(.playback)
      }
      player.play()
    case "pause":
      player.pause()
    case "volume":
      player.volume = (args?["volume"] as? NSNumber)?.floatValue ?? 1
    case "seek":
      let us = (args?["us"] as? NSNumber)?.int64Value ?? 0
      player.seek(to: CMTime(value: us, timescale: 1_000_000),
                  toleranceBefore: .zero, toleranceAfter: .zero) { _ in
        DispatchQueue.main.async { result(nil) }
      }
      return
    case "state":
      let seconds = player.currentTime().seconds
      result([
        "us": seconds.isFinite ? Int64((seconds * 1_000_000).rounded()) : 0,
        "playing": player.timeControlStatus != .paused,
        "ready": player.currentItem?.status == .readyToPlay,
        "failed": player.currentItem?.status == .failed,
      ])
      return
    case "dispose":
      player.pause()
      player.replaceCurrentItem(with: nil)
      players.removeValue(forKey: id)
    default:
      result(FlutterMethodNotImplemented)
      return
    }
    result(nil)
  }

  @MainActor private func prepare(_ path: String) async throws -> [String: Any]? {
    let asset = AVURLAsset(url: URL(fileURLWithPath: path))
    guard let track = try await asset.loadTracks(withMediaType: .video).first,
          let format = try await track.load(.formatDescriptions).first else { return nil }
    let clean = CMVideoFormatDescriptionGetCleanAperture(format, originIsAtTopLeft: true)
    let encoded = CMVideoFormatDescriptionGetDimensions(format)
    // A centered aperture has no signed offset and can use the normal player.
    guard abs(clean.midY - CGFloat(encoded.height) / 2) >= 0.5,
          clean.width > 0, clean.height > 0 else { return nil }

    let duration = try await asset.load(.duration)
    let transform = try await track.load(.preferredTransform)
    let presentation = CMVideoFormatDescriptionGetPresentationDimensions(
      format, usePixelAspectRatio: true, useCleanAperture: true
    )
    let upright = CGAffineTransform(scaleX: presentation.width / clean.width, y: 1)
      .concatenating(transform)
    let bounds = CGRect(origin: .zero, size: clean.size).applying(upright)
    guard duration.seconds.isFinite, duration.seconds > 0,
          bounds.width > 0, bounds.height > 0 else { return nil }

    // The compositor delivers the clean picture in its own coordinates.
    // Apply the track transform and normalize the displayed origin.
    let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
    layer.setTransform(
      upright.concatenating(.init(translationX: -bounds.minX, y: -bounds.minY)),
      at: .zero
    )
    let instruction = AVMutableVideoCompositionInstruction()
    instruction.timeRange = CMTimeRange(start: .zero, duration: duration)
    instruction.layerInstructions = [layer]
    let composition = AVMutableVideoComposition(propertiesOf: asset)
    composition.renderSize = bounds.size
    composition.instructions = [instruction]
    composition.sourceTrackIDForFrameTiming = track.trackID

    let item = AVPlayerItem(asset: asset)
    item.videoComposition = composition
    let player = AVPlayer(playerItem: item)
    player.audiovisualBackgroundPlaybackPolicy = .pauses
    let id = UUID().uuidString
    players[id] = player
    return [
      "id": id,
      "width": bounds.width,
      "height": bounds.height,
      "durationUs": CMTimeConvertScale(duration, timescale: 1_000_000, method: .default).value,
    ]
  }

  func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol {
    FlutterStandardMessageCodec.sharedInstance()
  }

  func create(withFrame frame: CGRect, viewIdentifier viewId: Int64,
              arguments args: Any?) -> FlutterPlatformView {
    let id = args as? String ?? ""
    return AperturePlatformView(frame: frame, player: players[id])
  }
}

private final class AperturePlatformView: NSObject, FlutterPlatformView {
  private final class Surface: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
  }

  private let surface: Surface

  init(frame: CGRect, player: AVPlayer?) {
    surface = Surface(frame: frame)
    super.init()
    let layer = surface.layer as! AVPlayerLayer
    layer.player = player
    layer.videoGravity = .resizeAspect
  }

  func view() -> UIView { surface }
}
