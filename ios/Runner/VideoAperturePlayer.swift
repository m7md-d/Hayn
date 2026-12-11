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
      let always = args?["always"] as? Bool ?? false
      Task { @MainActor in
        do {
          result(try await prepare(path, always: always))
        } catch {
          let e = error as NSError
          result(FlutterError(code: "video-playback", message: "\(e.domain):\(e.code)", details: nil))
        }
      }
      return
    }
    if call.method == "playTogether", let ids = args?["ids"] as? [String] {
      Task { @MainActor in
        do {
          try await playTogether(ids)
          result(nil)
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
      Self.usePlaybackSession()
      player.play()
    case "speed":
      // Only nudges a running player; a paused one must stay paused.
      if player.rate != 0 {
        player.rate = (args?["speed"] as? NSNumber)?.floatValue ?? 1
      }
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

  private static func usePlaybackSession() {
    let session = AVAudioSession.sharedInstance()
    if session.category != .playback && session.category != .playAndRecord {
      try? session.setCategory(.playback)
    }
  }

  /// Starts every player on the same host-clock instant. Separate play()
  /// calls start each decoder after its own warm-up, so side-by-side videos
  /// drift apart by a constant offset that seeking while paused never shows.
  @MainActor private func playTogether(_ ids: [String]) async throws {
    let group = ids.compactMap { players[$0] }
    guard !group.isEmpty, group.count == ids.count else {
      throw NSError(domain: "hayn.video", code: 1)
    }
    Self.usePlaybackSession()
    for player in group {
      var waited = 0
      while player.currentItem?.status == .unknown, waited < 100 {
        try await Task.sleep(nanoseconds: 20_000_000)
        waited += 1
      }
      guard player.currentItem?.status == .readyToPlay else {
        throw NSError(domain: "hayn.video", code: 2)
      }
    }
    // Without a shared source clock each player runs on its own audio
    // device clock and output latency, so frames started on the same host
    // instant still drift apart on screen.
    let clock = CMClockGetHostTimeClock()
    for player in group { player.sourceClock = clock }
    for player in group {
      player.pause()
      _ = await withCheckedContinuation { done in
        player.preroll(atRate: 1) { finished in done.resume(returning: finished) }
      }
    }
    let start = CMTimeAdd(CMClockGetTime(clock), CMTime(value: 1, timescale: 20))
    for player in group {
      player.setRate(1, time: player.currentTime(), atHostTime: start)
    }
  }

  @MainActor private func prepare(_ path: String, always: Bool) async throws -> [String: Any]? {
    let asset = AVURLAsset(url: URL(fileURLWithPath: path))
    guard let track = try await asset.loadTracks(withMediaType: .video).first,
          let format = try await track.load(.formatDescriptions).first else { return nil }
    let clean = CMVideoFormatDescriptionGetCleanAperture(format, originIsAtTopLeft: true)
    let encoded = CMVideoFormatDescriptionGetDimensions(format)
    let duration = try await asset.load(.duration)
    let transform = try await track.load(.preferredTransform)
    // A centered aperture has no signed offset and can use the normal player.
    guard abs(clean.midY - CGFloat(encoded.height) / 2) >= 0.5,
          clean.width > 0, clean.height > 0 else {
      guard always, duration.seconds.isFinite, duration.seconds > 0 else { return nil }
      // Callers that start players together need every side on this player,
      // without a composition: the layer shows a centered aperture correctly.
      let size = CMVideoFormatDescriptionGetPresentationDimensions(
        format, usePixelAspectRatio: true, useCleanAperture: true
      )
      let shown = CGRect(origin: .zero, size: size).applying(transform)
      guard shown.width > 0, shown.height > 0 else { return nil }
      return register(AVPlayerItem(asset: asset), size: shown.size, duration: duration)
    }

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
    return register(item, size: bounds.size, duration: duration)
  }

  @MainActor private func register(_ item: AVPlayerItem, size: CGSize,
                                   duration: CMTime) -> [String: Any] {
    let player = AVPlayer(playerItem: item)
    player.audiovisualBackgroundPlaybackPolicy = .pauses
    // Local files never need stall protection, and setRate(_:time:atHostTime:)
    // requires it off.
    player.automaticallyWaitsToMinimizeStalling = false
    let id = UUID().uuidString
    players[id] = player
    return [
      "id": id,
      "width": size.width,
      "height": size.height,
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
