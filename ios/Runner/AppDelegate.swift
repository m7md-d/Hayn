import AVFoundation
import CoreMedia
import Flutter
import ImageIO
import os
import Photos
import UIKit
import UniformTypeIdentifiers
import VideoToolbox

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    MusicRemoverNative.shared.prepareModels()
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  /// The topmost presented view controller of the key window — where a share
  /// sheet must be presented from.
  static func topViewController() -> UIViewController? {
    let root = UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
      .flatMap { $0.windows }
      .first { $0.isKeyWindow }?.rootViewController
    var top = root
    while let presented = top?.presentedViewController {
      top = presented
    }
    return top
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)

    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "HaynAperturePlayer") {
      let player = VideoAperturePlayer()
      registrar.register(player, withId: VideoAperturePlayer.viewType)
      let channel = FlutterMethodChannel(
        name: VideoAperturePlayer.viewType, binaryMessenger: registrar.messenger()
      )
      channel.setMethodCallHandler(player.handle)
    }

    // Cheap byte-size lookup for the media index. The Dart side
    // (MediaSizeChannel) treats any id we don't return as "fall back to the
    // slow path", so a failure here only costs speed, never correctness.
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "HaynMediaSize") {
      let channel = FlutterMethodChannel(
        name: "hayn/media_size",
        binaryMessenger: registrar.messenger()
      )
      channel.setMethodCallHandler { call, result in
        if call.method == "freeBytes" {
          // What the system would let us write, after purging its own caches
          // (docs/36: a batch pauses when this runs out).
          let home = URL(fileURLWithPath: NSHomeDirectory())
          let values = try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
          result(values?.volumeAvailableCapacityForImportantUsage.map { NSNumber(value: $0) })
          return
        }
        if call.method == "getHeads" {
          let ids = (call.arguments as? [String: Any])?["ids"] as? [String] ?? []
          DispatchQueue.global(qos: .utility).async {
            let heads = MediaSizeResolver.heads(ids)
            DispatchQueue.main.async { result(heads) }
          }
          return
        }
        guard call.method == "getSizes" else {
          result(FlutterMethodNotImplemented)
          return
        }
        let ids = (call.arguments as? [String: Any])?["ids"] as? [String] ?? []
        // PhotoKit lookups off the platform thread; reply back on main.
        DispatchQueue.global(qos: .userInitiated).async {
          let sizes = MediaSizeResolver.resolve(ids)
          DispatchQueue.main.async { result(sizes) }
        }
      }
    }

    // Video channel: the asset probe, and compression with the hardware
    // encoders (VideoCompressorNative, docs/27 §5); an export answers the call
    // when it ends.
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "HaynVideo") {
      let channel = FlutterMethodChannel(name: "hayn/video", binaryMessenger: registrar.messenger())
      channel.setMethodCallHandler { call, result in
        let args = call.arguments as? [String: Any]
        switch call.method {
        case "probe":
          // Read-only technical probe for a video asset (codec / fps / frame
          // count), which photo_manager doesn't expose. Offline only: never
          // pulls from iCloud; nil for non-videos or anything not local.
          let id = args?["id"] as? String ?? ""
          DispatchQueue.global(qos: .userInitiated).async {
            let info = VideoProbe.probe(id)
            DispatchQueue.main.async { result(info) }
          }
        case "encoders":
          result(VideoCompressorNative.encoders())
        case "currentFile", "canSaveEdit", "revision", "saveEdit":
          VideoLibraryEditing.handle(call.method, args: args, result: result)
        case "compress":
          guard let id = args?["id"] as? String, let input = args?["input"] as? String,
                let output = args?["output"] as? String else {
            result(FlutterError(code: "args", message: "missing arguments", details: nil))
            return
          }
          VideoCompressorNative.start(
            id: id, input: input, output: output,
            hevc: args?["hevc"] as? Bool ?? true,
            bitrate: (args?["bitrate"] as? NSNumber)?.intValue ?? 0,
            width: (args?["width"] as? NSNumber)?.intValue ?? 0,
            height: (args?["height"] as? NSNumber)?.intValue ?? 0,
            fps: (args?["fps"] as? NSNumber)?.intValue ?? 0,
            keepHdr: args?["keepHdr"] as? Bool ?? false,
            audioBitrate: (args?["audioBitrate"] as? NSNumber)?.intValue ?? 0,
            startUs: (args?["startUs"] as? NSNumber)?.int64Value,
            endUs: (args?["endUs"] as? NSNumber)?.int64Value,
            crop: (args?["crop"] as? [NSNumber])?.map(\.doubleValue),
            upscaleInput: (args?["upscaleInput"] as? [NSNumber])?.map(\.intValue),
            photoModel: args?["photoModel"] as? Bool ?? false
          ) { out, error in
            DispatchQueue.main.async {
              if let error { result(FlutterError(code: "export", message: error, details: nil)) } else { result(out) }
            }
          }
        case "progress":
          result(VideoCompressorNative.progress(args?["id"] as? String ?? ""))
        case "cancel":
          VideoCompressorNative.cancel(args?["id"] as? String ?? "")
          result(nil)
        default:
          result(FlutterMethodNotImplemented)
        }
      }
    }

    // Image upscaling: Fallin Soft on Core ML, tile by tile (docs/28).
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "HaynUpscale") {
      UpscaleNative.shared.register(with: registrar)
    }

    // On-device music removal (TIGER-DnR CoreML FP16 on Apple Neural Engine, docs/29).
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "HaynMusicRemoval") {
      let channel = FlutterMethodChannel(
        name: "hayn/music_removal",
        binaryMessenger: registrar.messenger()
      )
      channel.setMethodCallHandler { call, result in
        let args = call.arguments as? [String: Any]
        switch call.method {
        case "capabilities":
          result(MusicRemoverNative.shared.capabilities())
        case "process":
          guard let id = args?["id"] as? String,
                let inputPath = args?["inputPath"] as? String,
                let outputAudioPath = args?["outputAudioPath"] as? String else {
            result(FlutterError(code: "args", message: "missing arguments", details: nil))
            return
          }
          let strength = (args?["strength"] as? NSNumber)?.doubleValue ?? 1.0
          MusicRemoverNative.shared.start(
            id: id,
            inputPath: inputPath,
            outputAudioPath: outputAudioPath,
            strength: strength
          ) { out, code, message in
            if let code {
              result(FlutterError(code: code, message: message, details: nil))
            } else {
              result(out)
            }
          }
        case "progress":
          result(MusicRemoverNative.shared.progress(for: args?["id"] as? String ?? ""))
        case "cancel":
          MusicRemoverNative.shared.cancel(id: args?["id"] as? String ?? "")
          result(nil)
        case "pickAudioFile":
          MusicRemoverNative.shared.pickAudioFile(result: result)
        default:
          result(FlutterMethodNotImplemented)
        }
      }
    }

    // ImageIO image channel:
    //   • stripLossless: drop EXIF/GPS from HEIC/AVIF WITHOUT re-encoding
    //     (CGImageDestinationAddImageFromSource copies the coded image as-is).
    //   • encodeImage:   compress to HEIC/JPEG via ImageIO — no spurious alpha
    //     channel (so no "AlphaLast" warning) and carries the source's camera
    //     metadata when asked. Both return nil on any failure → Dart falls back.
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "HaynMetadata") {
      let channel = FlutterMethodChannel(
        name: "hayn/metadata",
        binaryMessenger: registrar.messenger()
      )
      channel.setMethodCallHandler { call, result in
        let args = call.arguments as? [String: Any]
        switch call.method {
        case "stripLossless":
          guard let typed = args?["bytes"] as? FlutterStandardTypedData else {
            result(nil)
            return
          }
          let data = typed.data
          DispatchQueue.global(qos: .userInitiated).async {
            let stripped = MetadataStripper.strip(data)
            DispatchQueue.main.async {
              result(stripped.map { FlutterStandardTypedData(bytes: $0) })
            }
          }
        // G2 device test: fail the tiles or the metadata copy after them.
        // Unoptimised (debug) builds only; Runner sets no DEBUG condition.
        case "debugHeicTilesFailure" where _isDebugAssertConfiguration():
          ImageEncoderNative.debugFailure = args?["mode"] as? String
          result(true)
        case "encodeImage":
          guard let typed = args?["bytes"] as? FlutterStandardTypedData,
                let format = args?["format"] as? String else {
            result(nil)
            return
          }
          let quality = (args?["quality"] as? NSNumber)?.intValue ?? 80
          let keepMetadata = (args?["keepMetadata"] as? Bool) ?? true
          // Time is independent of keepMetadata (its own toggle).
          let keepTime = (args?["keepOriginalTime"] as? Bool) ?? true
          // 0 = match the source's depth; 8 = re-encode the base at 8-bit
          // (colour precision only — HDR is governed separately).
          let bitDepth = (args?["bitDepth"] as? NSNumber)?.intValue ?? 0
          let toSdr = (args?["toSdr"] as? Bool) ?? false
          let bakeOrientation = (args?["bakeOrientation"] as? Bool) ?? false
          let fullFrame = (args?["fullFrame"] as? Bool) ?? true
          let data = typed.data
          DispatchQueue.global(qos: .userInitiated).async {
            var needsFullFrame = false
            var metadataPending = false
            let out = ImageEncoderNative.encode(
              data, format: format, quality: quality,
              keepMetadata: keepMetadata, keepOriginalTime: keepTime,
              targetDepth: bitDepth, toSdr: toSdr,
              bakeOrientation: bakeOrientation, size: Self.size(args),
              fullFrameAdmitted: fullFrame, needsFullFrame: &needsFullFrame,
              metadataPending: &metadataPending)
            DispatchQueue.main.async {
              if needsFullFrame {
                result(FlutterError(
                  code: "needsFullFrame",
                  message: "full-frame 16-bit redraw not admitted", details: nil))
              } else if metadataPending, let tiles = out {
                result(FlutterError(
                  code: "metadataPending",
                  message: "tiles without the metadata ImageIO refused",
                  details: FlutterStandardTypedData(bytes: tiles)))
              } else {
                result(out.map { FlutterStandardTypedData(bytes: $0) })
              }
            }
          }
        // A PNG file too large to decode whole or to send over (IMG-75).
        case "encodePngFile":
          guard let path = args?["path"] as? String,
                let format = args?["format"] as? String else {
            result(nil)
            return
          }
          let quality = (args?["quality"] as? NSNumber)?.intValue ?? 80
          let tenBit = (args?["bitDepth"] as? NSNumber)?.intValue == 10
          DispatchQueue.global(qos: .userInitiated).async {
            let out = PngFileEncoder.encode(
              path: path, format: format, quality: quality, tenBit: tenBit)
            DispatchQueue.main.async {
              result(out.map { FlutterStandardTypedData(bytes: $0) })
            }
          }
        case "probeImage":
          guard let typed = args?["bytes"] as? FlutterStandardTypedData else {
            result(nil)
            return
          }
          let data = typed.data
          DispatchQueue.global(qos: .userInitiated).async {
            let info = ImageProbeNative.probe(data)
            DispatchQueue.main.async { result(info) }
          }
        case "bakeUpright":
          guard let typed = args?["bytes"] as? FlutterStandardTypedData else {
            result(nil)
            return
          }
          let keepMeta = (args?["keepMetadata"] as? Bool) ?? true
          let keepTime2 = (args?["keepOriginalTime"] as? Bool) ?? true
          let toSdr = (args?["toSdr"] as? Bool) ?? false
          let data = typed.data
          DispatchQueue.global(qos: .userInitiated).async {
            let out = ImageBaker.bakeUprightPng(
              data, keepMetadata: keepMeta, keepOriginalTime: keepTime2,
              toSdr: toSdr, size: Self.size(args))
            DispatchQueue.main.async {
              result(out.map { FlutterStandardTypedData(bytes: $0) })
            }
          }
        case "cropImage":
          guard let typed = args?["bytes"] as? FlutterStandardTypedData,
                let format = args?["format"] as? String else {
            result(nil)
            return
          }
          let rot = (args?["rotationQuarters"] as? NSNumber)?.intValue ?? 0
          let flipH = (args?["flipH"] as? Bool) ?? false
          let flipV = (args?["flipV"] as? Bool) ?? false
          let fl = (args?["fl"] as? NSNumber)?.doubleValue ?? 0.0
          let ft = (args?["ft"] as? NSNumber)?.doubleValue ?? 0.0
          let fw = (args?["fw"] as? NSNumber)?.doubleValue ?? 1.0
          let fh = (args?["fh"] as? NSNumber)?.doubleValue ?? 1.0
          let quality = (args?["quality"] as? NSNumber)?.intValue ?? 90
          let bitDepth = (args?["bitDepth"] as? NSNumber)?.intValue ?? 0
          let toSdr = (args?["toSdr"] as? Bool) ?? false
          // Dart's alpha fact (the container's alpha item), for sources whose
          // ImageIO properties do not say HasAlpha (Hayn IMG-49).
          let hasAlpha = (args?["hasAlpha"] as? Bool) ?? false
          let data = typed.data
          DispatchQueue.global(qos: .userInitiated).async {
            let out = RegionCropperNative.crop(
              data, rotationQuarters: rot, flipH: flipH, flipV: flipV,
              fl: fl, ft: ft, fw: fw, fh: fh,
              format: format, quality: quality,
              targetDepth: bitDepth, toSdr: toSdr, knownAlpha: hasAlpha)
            DispatchQueue.main.async {
              result(out.map { FlutterStandardTypedData(bytes: $0) })
            }
          }
        case "stripDates":
          guard let typed = args?["bytes"] as? FlutterStandardTypedData else {
            result(nil)
            return
          }
          let data = typed.data
          DispatchQueue.global(qos: .userInitiated).async {
            let stripped = ImageEncoderNative.stripDatesLossless(data)
            DispatchQueue.main.async {
              result(stripped.map { FlutterStandardTypedData(bytes: $0) })
            }
          }
        case "editAssetInPlace":
          guard let id = args?["id"] as? String,
                let typed = args?["bytes"] as? FlutterStandardTypedData,
                let format = args?["format"] as? String else {
            result(["status": "refused", "reason": "missing arguments"])
            return
          }
          InPlaceEditorNative.edit(id: id, bytes: typed.data, format: format) { answer in
            DispatchQueue.main.async { result(answer) }
          }
        case "inPlaceSupport":
          guard let id = args?["id"] as? String else {
            result(["ok": false, "reason": "missing id"])
            return
          }
          result(InPlaceEditorNative.support(id: id))
        case "replaceWithCopy":
          guard let id = args?["id"] as? String,
                let typed = args?["bytes"] as? FlutterStandardTypedData,
                let filename = args?["filename"] as? String else {
            result(["status": "refused", "reason": "missing arguments"])
            return
          }
          let keepLocation = args?["keepLocation"] as? Bool ?? false
          OriginalReplacerNative.replaceWithCopy(
            id: id, bytes: typed.data, filename: filename, keepLocation: keepLocation
          ) { answer in
            DispatchQueue.main.async { result(answer) }
          }
        case "deleteAssets":
          guard let ids = args?["ids"] as? [String] else {
            result("refused")
            return
          }
          OriginalReplacerNative.delete(ids: ids) { answer in
            DispatchQueue.main.async { result(answer) }
          }
        // Test only (ios_in_place_test.dart): a Live Photo from a still and
        // its paired video, so the Live Photo path runs on a real asset.
        case "debugSaveLivePhoto":
          guard let photo = args?["photo"] as? String,
                let video = args?["video"] as? String else {
            result(nil)
            return
          }
          InPlaceEditorNative.debugSaveLivePhoto(photo: photo, video: video) { answer in
            DispatchQueue.main.async { result(answer) }
          }
        // Test only (EDIT-15): an album of [ids] in order, a favourite, and
        // an album's order as Photos holds it.
        case "debugMakeAlbum":
          guard let title = args?["title"] as? String,
                let ids = args?["ids"] as? [String] else {
            result(nil)
            return
          }
          InPlaceEditorNative.debugMakeAlbum(title: title, ids: ids) { id in
            DispatchQueue.main.async { result(id) }
          }
        case "debugAlbumOrder":
          guard let id = args?["id"] as? String,
                let album = PHAssetCollection.fetchAssetCollections(
                  withLocalIdentifiers: [id], options: nil).firstObject else {
            result(nil)
            return
          }
          var ids: [String] = []
          PHAsset.fetchAssets(in: album, options: nil).enumerateObjects { a, _, _ in
            ids.append(a.localIdentifier)
          }
          result(ids)
        case "debugSetFavorite":
          guard let id = args?["id"] as? String,
                let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else {
            result(false)
            return
          }
          PHPhotoLibrary.shared().performChanges({
            PHAssetChangeRequest(for: asset).isFavorite = true
          }) { ok, _ in DispatchQueue.main.async { result(ok) } }
        // Test only (docs/27): how AVFoundation sees a research video, and
        // the device's VideoToolbox encoders.
        case "debugVideoProbe":
          guard let path = args?["path"] as? String else {
            result(nil)
            return
          }
          let times = (args?["timesUs"] as? [NSNumber])?.map { $0.int64Value } ?? []
          // AVAssetImageGenerator.image(at:) needs iOS 16 (test only).
          guard #available(iOS 16.0, *) else {
            result(nil)
            return
          }
          VideoResearchNative.probe(path: path, timesUs: times) { answer in
            DispatchQueue.main.async { result(answer) }
          }
        case "debugVideoEncoders":
          result(VideoResearchNative.encoders())
        case "debugAssetState":
          guard let id = args?["id"] as? String else {
            result(nil)
            return
          }
          result(InPlaceEditorNative.debugAssetState(id: id))
        case "readCurrentAssetBytes":
          guard let id = args?["id"] as? String else {
            result(nil)
            return
          }
          InPlaceEditorNative.readCurrentBytes(id: id) { data, failure in
            DispatchQueue.main.async {
              if let failure = failure {
                // An edited rendition exists but cannot be read: never fall
                // back to the unedited original (EDIT-09).
                result(FlutterError(code: "unavailable", message: failure, details: nil))
              } else {
                result(data.map { FlutterStandardTypedData(bytes: $0) })
              }
            }
          }
        case "readFullAssetBytes":
          guard let id = args?["id"] as? String else {
            result(nil)
            return
          }
          InPlaceEditorNative.readFullBytes(id: id) { data, failure in
            DispatchQueue.main.async {
              result(data.map { FlutterStandardTypedData(bytes: $0) }
                ?? FlutterError(code: "unavailable", message: failure, details: nil))
            }
          }
        // Memory for the heavy-work gate (RUN-02): what the app can still
        // allocate before jetsam ends it. 0 off a device (the simulator has no
        // limit), which reads as unknown, never as none. iOS reports no
        // threshold: 100 MB stays free.
        case "memoryInfo":
          let available = os_proc_available_memory()
          result(available > 0
            ? ["available": Int(available), "threshold": 100 << 20]
            : nil)
        default:
          result(FlutterMethodNotImplemented)
        }
      }
    }

    // The screen stays on while tasks run (AUD-33).
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "HaynScreen") {
      FlutterMethodChannel(name: "hayn/screen", binaryMessenger: registrar.messenger())
        .setMethodCallHandler { call, result in
          guard call.method == "keepOn" else {
            result(FlutterMethodNotImplemented)
            return
          }
          UIApplication.shared.isIdleTimerDisabled = call.arguments as? Bool ?? false
          result(nil)
        }
    }

    // OS share sheet (UIActivityViewController). A user-initiated handoff — the
    // app makes no network call; nothing leaves the device unless the user picks
    // a destination. Kept as a tiny native channel so we add no third-party
    // dependency to a deliberately offline app.
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "HaynShare") {
      let channel = FlutterMethodChannel(
        name: "hayn/share",
        binaryMessenger: registrar.messenger()
      )
      channel.setMethodCallHandler { call, result in
        guard call.method == "shareFiles" else {
          result(FlutterMethodNotImplemented)
          return
        }
        let paths = (call.arguments as? [String: Any])?["paths"] as? [String] ?? []
        let urls = paths.map { URL(fileURLWithPath: $0) }
        DispatchQueue.main.async {
          guard !urls.isEmpty, let top = AppDelegate.topViewController() else {
            result(nil)
            return
          }
          let vc = UIActivityViewController(
            activityItems: urls, applicationActivities: nil)
          // iPad requires a popover anchor or it crashes.
          if let pop = vc.popoverPresentationController {
            pop.sourceView = top.view
            pop.sourceRect = CGRect(
              x: top.view.bounds.midX, y: top.view.bounds.midY,
              width: 0, height: 0)
            pop.permittedArrowDirections = []
          }
          top.present(vc, animated: true)
          result(nil)
        }
      }
    }

    // Tiled region reader for JPEG and HEIC (PERF-03, docs/23-LARGE-IMAGES.md §4).
    // Speaks the same channel protocol as Android's RegionDecoders.kt so the
    // viewer and compare screen zoom 200 MP photos with bounded memory (12–40 MB).
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "HaynRegion") {
      let channel = FlutterMethodChannel(
        name: "hayn/region",
        binaryMessenger: registrar.messenger()
      )
      channel.setMethodCallHandler { call, result in
        let args = call.arguments as? [String: Any]
        switch call.method {
        case "open":
          guard let path = args?["path"] as? String else {
            result(nil)
            return
          }
          let orientation = (args?["orientation"] as? NSNumber)?.intValue ?? 0
          DispatchQueue.global(qos: .userInitiated).async {
            let opened = RegionDecodersNative.open(
              path: path, orientation: orientation,
              atOnce: args?["atOnce"] as? Bool ?? false)
            DispatchQueue.main.async { result(opened) }
          }
        case "tiles":
          guard let id = (args?["id"] as? NSNumber)?.intValue,
                let rectData = args?["rect"] as? FlutterStandardTypedData,
                let cutsData = args?["cuts"] as? FlutterStandardTypedData else {
            result(nil)
            return
          }
          let sample = (args?["sample"] as? NSNumber)?.intValue ?? 1
          let rect = Self.int32Array(rectData.data)
          let cuts = Self.int32Array(cutsData.data)
          guard rect.count == 4 else {
            result(nil)
            return
          }
          DispatchQueue.global(qos: .userInitiated).async {
            let tiles = RegionDecodersNative.tiles(
              id: id, left: rect[0], top: rect[1], right: rect[2], bottom: rect[3],
              cuts: cuts, sample: sample)
            DispatchQueue.main.async { result(tiles) }
          }
        case "close":
          if let id = (args?["id"] as? NSNumber)?.intValue {
            DispatchQueue.global(qos: .utility).async {
              RegionDecodersNative.close(id: id)
            }
          }
          result(nil)
        default:
          result(FlutterMethodNotImplemented)
        }
      }
    }
  }

  /// The upright size asked for (IMG-78); nil for the image's own.
  private static func size(_ args: [String: Any]?) -> CGSize? {
    guard let width = (args?["width"] as? NSNumber)?.intValue, width > 0,
          let height = (args?["height"] as? NSNumber)?.intValue, height > 0 else {
      return nil
    }
    return CGSize(width: width, height: height)
  }

  private static func int32Array(_ data: Data) -> [Int] {
    let count = data.count / MemoryLayout<Int32>.size
    if count == 0 { return [] }
    return data.withUnsafeBytes { raw in
      let buf = raw.bindMemory(to: Int32.self)
      return (0..<count).map { Int(buf[$0]) }
    }
  }
}

/// Reads a video's codec, frame rate and frame count via AVFoundation.
private enum VideoProbe {
  static func probe(_ id: String) -> [String: Any]? {
    if id.isEmpty { return nil }
    let assets = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil)
    guard let asset = assets.firstObject, asset.mediaType == .video else {
      return nil
    }

    let options = PHVideoRequestOptions()
    options.isNetworkAccessAllowed = false // offline only (no iCloud pull)
    // The original's track, not a fast derivative whose codec and frame rate
    // may differ (Hayn RUN-14); a local original is a file, not a transcode.
    options.version = .original
    options.deliveryMode = .highQualityFormat

    // The handler may run after the wait timed out: the result is published
    // under a lock, and nothing is written once the caller has left (RUN-14).
    final class Box {
      let lock = NSLock()
      var value: [String: Any]?
      var closed = false
    }
    let box = Box()
    let semaphore = DispatchSemaphore(value: 0)
    PHImageManager.default().requestAVAsset(forVideo: asset, options: options) {
      avAsset, _, _ in
      defer { semaphore.signal() }
      guard let track = avAsset?.tracks(withMediaType: .video).first else { return }
      let fps = Double(track.nominalFrameRate)
      let seconds = track.timeRange.duration.seconds
      let frames = (fps > 0 && seconds.isFinite) ? Int((fps * seconds).rounded()) : 0
      var codec = ""
      if let desc = track.formatDescriptions.first {
        let subType = CMFormatDescriptionGetMediaSubType(desc as! CMFormatDescription)
        codec = VideoProbe.fourCC(subType)
      }
      box.lock.lock()
      if !box.closed { box.value = ["codec": codec, "fps": fps, "frames": frames] }
      box.lock.unlock()
    }
    // Bounded wait so a stuck request can't hang the worker forever.
    _ = semaphore.wait(timeout: .now() + 8)
    box.lock.lock()
    box.closed = true
    let out = box.value
    box.lock.unlock()
    return out
  }

  /// Map a CoreMedia FourCC to a friendly codec name.
  static func fourCC(_ code: FourCharCode) -> String {
    let chars = [
      Character(UnicodeScalar((code >> 24) & 0xFF)!),
      Character(UnicodeScalar((code >> 16) & 0xFF)!),
      Character(UnicodeScalar((code >> 8) & 0xFF)!),
      Character(UnicodeScalar(code & 0xFF)!),
    ]
    let raw = String(chars).trimmingCharacters(in: .whitespaces)
    switch raw.lowercased() {
    case "hvc1", "hev1": return "HEVC (H.265)"
    case "avc1", "avc3": return "H.264"
    case "av01": return "AV1"
    case "vp09": return "VP9"
    case "mp4v": return "MPEG-4"
    case "jpeg": return "Motion JPEG"
    default: return raw
    }
  }
}

/// Strips EXIF/GPS/IPTC/TIFF metadata from an image while copying the coded
/// image data losslessly (no re-encode) and PRESERVING display orientation.
/// Works for any container ImageIO can read/write (HEIC, AVIF on iOS 16+,
/// JPEG, PNG…). Returns nil if the image can't be read or written.
private enum MetadataStripper {
  static func strip(_ data: Data) -> Data? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
      NSLog("hayn/metadata: CGImageSourceCreateWithData failed")
      return nil
    }
    guard let uti = CGImageSourceGetType(source) else {
      NSLog("hayn/metadata: CGImageSourceGetType returned nil")
      return nil
    }
    let count = CGImageSourceGetCount(source)
    guard count > 0 else {
      NSLog("hayn/metadata: image count is 0")
      return nil
    }

    let out = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(
      out as CFMutableData, uti, count, nil
    ) else {
      // Most likely an unwritable container on this OS (e.g. AVIF write).
      NSLog("hayn/metadata: CGImageDestinationCreateWithData failed for \(uti)")
      return nil
    }

    // Remove all privacy-bearing metadata dictionaries and clear XMP metadata
    // while leaving display orientation and pixel/colour data untouched.
    let srcProps = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
      as? [CFString: Any]
    var stripProps: [CFString: Any] = [
      kCGImagePropertyExifDictionary: kCFNull as Any,
      kCGImagePropertyGPSDictionary: kCFNull as Any,
      kCGImagePropertyTIFFDictionary: kCFNull as Any,
      kCGImagePropertyIPTCDictionary: kCFNull as Any,
      kCGImagePropertyExifAuxDictionary: kCFNull as Any,
      kCGImagePropertyMakerAppleDictionary: kCFNull as Any,
      kCGImagePropertyMakerCanonDictionary: kCFNull as Any,
      kCGImagePropertyMakerNikonDictionary: kCFNull as Any,
      kCGImagePropertyMakerMinoltaDictionary: kCFNull as Any,
      kCGImagePropertyMakerFujiDictionary: kCFNull as Any,
      kCGImagePropertyMakerOlympusDictionary: kCFNull as Any,
      kCGImagePropertyMakerPentaxDictionary: kCFNull as Any,
      kCGImageDestinationMetadata: CGImageMetadataCreateMutable(),
      kCGImageDestinationMergeMetadata: false,
    ]
    if let o = srcProps?[kCGImagePropertyOrientation] {
      stripProps[kCGImagePropertyOrientation] = o
    }
    for i in 0..<count {
      CGImageDestinationAddImageFromSource(
        dest, source, i, stripProps as CFDictionary)
    }

    guard CGImageDestinationFinalize(dest) else {
      NSLog("hayn/metadata: CGImageDestinationFinalize failed for \(uti)")
      return nil
    }
    let result = out as Data
    // Refuse a wildly larger output (a real re-encode) so strip can never
    // balloon a file; a lossless copy is ≤ the original.
    if result.isEmpty || result.count > data.count {
      NSLog("hayn/metadata: output \(result.count) vs original \(data.count) — refused")
      return nil
    }
    NSLog("hayn/metadata: stripped \(data.count) → \(result.count) (\(uti))")
    return result
  }
}

/// Compresses image data to HEIC or JPEG using ImageIO directly. Decoding
/// straight to the source's CGImage means an opaque photo stays opaque (no
/// spurious alpha → no "AlphaLast" warning, no size bloat) and a 10-bit photo
/// stays 10-bit. The source's colour profile rides along inside the CGImage;
/// display orientation is always kept. Metadata is handled by COPYING the whole
/// source property set and then removing only what the toggles say to drop, so
/// we always know exactly what survives. The HDR gain map is tied to
/// keepMetadata (Photos needs the maker-note headroom we only keep then to
/// render HDR), and is INDEPENDENT of bit depth.
///
/// [keepOriginalTime]: when false, the in-file capture date is removed so a
/// re-dated copy isn't stamped with the original time (time is its own toggle).
/// [targetDepth]: 0 = match the source; 8 = re-encode the base at 8-bit (colour
/// precision only — does NOT drop HDR); 10 = a 10-bit HEIC even from an 8-bit
/// source, the user's choice (IMG-23): ImageIO writes the depth of the image
/// it is given, so that image is drawn at 16 bits first.
///
/// Returns nil if the source can't be decoded or the format isn't writable on
/// this OS (e.g. a device with no HEVC encoder) — the Dart side then falls back.
///
/// [fullFrameAdmitted]: false when the caller's memory admission covers only
/// the tiles. A 10-bit HEIC that would need the full-frame 16-bit redraw
/// then returns nil with [needsFullFrame] set, before drawing, so the caller
/// can grow its admission first (G2).
///
/// [metadataPending]: the tiles came out but ImageIO refused to copy the
/// metadata onto them. The tiles are returned as they are, for DarkLib to
/// write the metadata: a metadata failure is not a reason to redraw the
/// pixels at eight times the memory (G2, user decision 2026-12-20).
///
/// [size]: the upright size to write, smaller than the source's (IMG-78). For
/// photos whose HDR gain map goes with them; the rest is resized before.
private enum ImageEncoderNative {
  /// Debug builds only (`debugHeicTilesFailure`): "tiles" or "metadata".
  static var debugFailure: String?

  static func encode(
    _ data: Data, format: String, quality: Int, keepMetadata: Bool,
    keepOriginalTime: Bool, targetDepth: Int, toSdr: Bool,
    bakeOrientation: Bool = false, size: CGSize? = nil,
    fullFrameAdmitted: Bool, needsFullFrame: inout Bool,
    metadataPending: inout Bool
  ) -> Data? {
    let wantLazySource = targetDepth == 10 && format.lowercased() == "heic"
    let srcOpts: CFDictionary? = wantLazySource
      ? ([kCGImageSourceShouldCache: false, kCGImageSourceShouldCacheImmediately: false] as CFDictionary)
      : nil
    guard let source = CGImageSourceCreateWithData(data as CFData, srcOpts) else {
      NSLog("hayn/encode: source create failed")
      return nil
    }
    guard CGImageSourceGetCount(source) > 0,
          var image = SdrDecode.primary(source, toSdr: toSdr) else {
      NSLog("hayn/encode: decode failed")
      return nil
    }

    let fullWidth = image.width
    let uti: CFString
    switch format.lowercased() {
    case "heic": uti = "public.heic" as CFString
    case "jpeg", "jpg": uti = "public.jpeg" as CFString
    case "png": uti = "public.png" as CFString
    default:
      NSLog("hayn/encode: unsupported format \(format)")
      return nil
    }

    let srcProps = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
      as? [CFString: Any]
    if let size = size {
      let turned = ((srcProps?[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1) >= 5
      guard let small = ImageBaker.bake(
        image, exifOrientation: 1,
        size: turned ? CGSize(width: size.height, height: size.width) : size
      ) else {
        NSLog("hayn/encode: resize failed")
        return nil
      }
      image = small
    }
    // For opaque SDR 10-bit HEIC from an 8-bit source (no HDR gain map to
    // copy), encode via bounded-memory 512×512 VideoToolbox HEVC Main10 tiles
    // so even a 200 MP 8-bit photo encodes at 10 bits without a 1.56 GB
    // full-frame 16-bit redraw (M-09 / RUN-01). Transparent sources or gain-map
    // copies fall through to ImageIO's redraw16Bit below.
    let a0 = image.alphaInfo
    let hasAlpha0 = !(a0 == .none || a0 == .noneSkipFirst || a0 == .noneSkipLast)
    var hasGainMap0 = false
    if keepMetadata && !toSdr {
      if #available(iOS 14.1, *) {
        hasGainMap0 = CGImageSourceCopyAuxiliaryDataInfoAtIndex(
          source, 0, kCGImageAuxiliaryDataTypeHDRGainMap) != nil
      }
      if !hasGainMap0, #available(iOS 18.0, *) {
        hasGainMap0 = CGImageSourceCopyAuxiliaryDataInfoAtIndex(
          source, 0, kCGImageAuxiliaryDataTypeISOGainMap) != nil
      }
    }
    // Tiles redraw a crop of the source per tile: only JPEG and HEIC decode
    // just that region (M-07); a PNG or WebP would decode whole per tile or be
    // cached whole, outside the bounded estimate (Hayn RUN-07).
    let wantTiledHeic10 = size == nil && targetDepth == 10 && format.lowercased() == "heic"
      && image.bitsPerComponent <= 8 && !hasAlpha0 && !hasGainMap0
      && ImageEncoderNative.decodesByRegion(source)
    if wantTiledHeic10 {
      let srcOri =
        (srcProps?[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
      if Self.debugFailure != "tiles", let tiled = HeicTilesNative.encode(
        data: data, source: source, srcProps: srcProps, cropRect: nil,
        orientation: srcOri, quality: quality, tenBit: true
      ) {
        if !keepMetadata {
          NSLog("hayn/encode: tiled-heic10 q\(quality) ori\(srcOri) "
            + "\(data.count) → \(tiled.count)")
          return tiled
        }
        if Self.debugFailure != "metadata", let withMeta = Self.copyMetadataLossless(
          from: source, onto: tiled, keepOriginalTime: keepOriginalTime
        ) {
          NSLog("hayn/encode: tiled-heic10+meta q\(quality) ori\(srcOri) "
            + "keepTime:\(keepOriginalTime) \(data.count) → \(withMeta.count)")
          return withMeta
        }
        NSLog("hayn/encode: tiled-heic10 metadata copy refused; tiles returned")
        metadataPending = true
        return tiled
      }
      // VideoToolbox Main10 failed (e.g. unsupported runtime): ImageIO's
      // redraw16Bit below holds the whole frame at 16 bytes a pixel, which the
      // memory gate did not admit; past 50 MP that is refused rather than
      // risked (RUN-07).
      if image.width * image.height > 50_000_000 {
        NSLog("hayn/encode: tiled-heic10 failed at \(image.width)x\(image.height); no full-frame fallback")
        return nil
      }
      NSLog("hayn/encode: tiled-heic10 failed; full-frame redraw")
    }

    // The 16-bit redraw below (with the orientation bake before it) is the
    // full-frame cost the tiles avoid: only once it was admitted (G2).
    if targetDepth == 10 && format.lowercased() == "heic"
      && image.bitsPerComponent <= 8 && !fullFrameAdmitted {
      NSLog("hayn/encode: full-frame heic10 not admitted at \(image.width)x\(image.height)")
      needsFullFrame = true
      return nil
    }

    // When DarkLib will carry canonical metadata afterwards, pixels must be
    // physically upright because DarkLib's metadata model normalises EXIF
    // Orientation to 1 (IMG-26). Orientation 1 is a zero-copy no-op.
    if bakeOrientation {
      let orientation =
        (srcProps?[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
      if orientation != 1 {
        guard let upright = ImageBaker.bake(image, exifOrientation: orientation) else {
          NSLog("hayn/encode: orientation bake failed for ori\(orientation)")
          return nil
        }
        image = upright
      }
    }

    // Re-encode the base at 8-bit when asked (a 10-bit source → 8-bit). This is
    // COLOUR PRECISION only; the HDR gain map below is independent and is kept
    // regardless, so an 8-bit photo can still be HDR.
    let force8Bit = targetDepth == 8 && image.bitsPerComponent > 8
    if force8Bit {
      guard let flat = Self.redraw8Bit(image) else {
        NSLog("hayn/encode: 8-bit redraw failed")
        return nil
      }
      image = flat
    }
    // ImageIO keeps the depth of what it is given: an 8-bit image made a
    // 10-bit request an 8-bit HEIC (M-08). Drawn at 16 bits, it writes 10
    // (macOS 15.7.9, M-08 step 4). Costs 8 bytes a pixel while it encodes.
    let force10Bit = targetDepth == 10 && format.lowercased() == "heic"
      && image.bitsPerComponent <= 8
    if force10Bit {
      guard let deep = Self.redraw16Bit(image) else {
        NSLog("hayn/encode: 16-bit redraw failed")
        return nil
      }
      image = deep
    }

    let out = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(
      out as CFMutableData, uti, 1, nil
    ) else {
      // Format not writable here (old device w/o HEVC) → caller falls back.
      NSLog("hayn/encode: destination create failed for \(uti)")
      return nil
    }

    let q = max(0.0, min(1.0, Double(quality) / 100.0))
    var props = Self.buildProperties(
      srcProps, quality: q,
      keepMetadata: keepMetadata, keepOriginalTime: keepOriginalTime,
      bakeOrientation: bakeOrientation)
    // The source's Depth (8) copied with its metadata made ImageIO write the
    // 16-bit redraw as an 8-bit HEIC (IMG-68).
    if force10Bit || force8Bit { props.removeValue(forKey: kCGImagePropertyDepth) }
    if size != nil, var exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] {
      exif[kCGImagePropertyExifPixelXDimension] = image.width
      exif[kCGImagePropertyExifPixelYDimension] = image.height
      props[kCGImagePropertyExifDictionary] = exif
    }
    CGImageDestinationAddImage(dest, image, props as CFDictionary)

    // The HDR gain map (Apple stores HDR as a base image + this auxiliary) is
    // tied to keepMetadata: Photos needs the maker-note HDR headroom — which we
    // only keep then — to actually RENDER HDR. Copying the gain map without that
    // metadata would make the file CLAIM HDR yet look flat, so we keep them
    // together. Independent of bit depth. An SDR rendition never gets one.
    if keepMetadata && !toSdr {
      var auxTypes: [CFString] = []
      if #available(iOS 14.1, *) {
        auxTypes.append(kCGImageAuxiliaryDataTypeHDRGainMap)
      }
      if #available(iOS 18.0, *) {
        auxTypes.append(kCGImageAuxiliaryDataTypeISOGainMap)
      }
      for auxType in auxTypes {
        if let aux = CGImageSourceCopyAuxiliaryDataInfoAtIndex(
          source, 0, auxType) {
          CGImageDestinationAddAuxiliaryDataInfo(
            dest, auxType,
            size == nil ? aux : Self.shrunkGainMap(aux, by: image.width, of: fullWidth))
        }
      }
    }

    guard CGImageDestinationFinalize(dest) else {
      NSLog("hayn/encode: finalize failed for \(uti)")
      return nil
    }
    let result = out as Data
    if result.isEmpty { return nil }
    NSLog("hayn/encode: \(format) q\(quality) keepMeta:\(keepMetadata) "
      + "keepTime:\(keepOriginalTime) 8bit:\(force8Bit) 10bit:\(force10Bit) "
      + "\(data.count) → \(result.count)")
    return result
  }

  /// Apple's 8-bit grey gain map, reduced as its photo was so a small photo does
  /// not carry a map larger than itself. Any other layout as it is: readers
  /// stretch the map over the photo whatever the two sizes are.
  private static func shrunkGainMap(_ aux: CFDictionary, by width: Int, of full: Int)
    -> CFDictionary
  {
    guard var info = aux as? [CFString: Any],
          var layout = info[kCGImageAuxiliaryDataInfoDataDescription] as? [CFString: Any],
          (layout[kCGImagePropertyPixelFormat] as? NSNumber)?.uint32Value
            == kCVPixelFormatType_OneComponent8,
          let data = info[kCGImageAuxiliaryDataInfoData] as? Data,
          let w = layout[kCGImagePropertyWidth] as? Int,
          let h = layout[kCGImagePropertyHeight] as? Int,
          let stride = layout[kCGImagePropertyBytesPerRow] as? Int,
          data.count >= stride * h, full > 0,
          let provider = CGDataProvider(data: data as CFData) else { return aux }
    let toW = max(1, w * width / full)
    let toH = max(1, h * width / full)
    let grey = CGColorSpaceCreateDeviceGray()
    guard let map = CGImage(
      width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: stride,
      space: grey, bitmapInfo: [], provider: provider, decode: nil,
      shouldInterpolate: true, intent: .defaultIntent),
      let ctx = CGContext(
        data: nil, width: toW, height: toH, bitsPerComponent: 8, bytesPerRow: toW,
        space: grey, bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return aux }
    ctx.interpolationQuality = .high
    ctx.draw(map, in: CGRect(x: 0, y: 0, width: toW, height: toH))
    guard let pixels = ctx.data else { return aux }
    layout[kCGImagePropertyWidth] = toW
    layout[kCGImagePropertyHeight] = toH
    layout[kCGImagePropertyBytesPerRow] = toW
    info[kCGImageAuxiliaryDataInfoDataDescription] = layout
    info[kCGImageAuxiliaryDataInfoData] = Data(bytes: pixels, count: toW * toH)
    return info as CFDictionary
  }

  /// Build destination properties by COPYING the whole source set and then
  /// removing only what the toggles say to drop — so we always know exactly what
  /// survives (no blind "keep" call). Time is governed by keepOriginalTime,
  /// independent of keepMetadata.
  static func buildProperties(
    _ srcProps: [CFString: Any]?, quality: Double,
    keepMetadata: Bool, keepOriginalTime: Bool,
    bakeOrientation: Bool = false
  ) -> [CFString: Any] {
    var props: [CFString: Any] =
      [kCGImageDestinationLossyCompressionQuality: quality]
    guard let src = srcProps else { return props }

    if keepMetadata {
      for (k, v) in src { props[k] = v } // copy everything…
      if bakeOrientation {
        props[kCGImagePropertyOrientation] = 1
        if var tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
          tiff[kCGImagePropertyTIFFOrientation] = 1
          props[kCGImagePropertyTIFFDictionary] = tiff
        }
      }
      if !keepOriginalTime { Self.removeDateTags(&props) } // …then drop the date
    } else {
      // Privacy (or DarkLib canonical metadata handoff): keep ONLY display
      // orientation unless pixels were already baked upright. Colour fidelity
      // rides inside the CGImage, so dropping the profile name here doesn't
      // shift colour.
      if !bakeOrientation, let o = src[kCGImagePropertyOrientation] {
        props[kCGImagePropertyOrientation] = o
      }
      if !keepOriginalTime { Self.removeDateTags(&props) }
    }
    return props
  }

  /// Losslessly copies the source image's metadata (EXIF, GPS, TIFF, IPTC,
  /// XMP) onto an already-encoded container (the tiled HEIC) without
  /// re-encoding pixels. Its orientation is set to 1 (the container's
  /// irot/imir carries it), and its dates go when [keepOriginalTime] is off.
  /// Uses the CGImageMetadata API: `CGImageDestinationCopyImageSource` takes
  /// only `kCGImageDestinationMetadata` and a few keys as options, so the
  /// property dictionaries passed before were refused and the "+meta" output
  /// fell back to the full-frame redraw (Hayn IMG-33).
  static func copyMetadataLossless(
    from source: CGImageSource, onto target: Data, keepOriginalTime: Bool
  ) -> Data? {
    guard let meta = CGImageSourceCopyMetadataAtIndex(source, 0, nil),
          let mutable = CGImageMetadataCreateMutableCopy(meta) else { return nil }
    for path in ["tiff:Orientation", "exif:PixelXDimension", "exif:PixelYDimension",
                 "tiff:ImageWidth", "tiff:ImageLength"] {
      CGImageMetadataRemoveTagWithPath(mutable, nil, path as CFString)
    }
    if !keepOriginalTime { Self.removeDateTags(mutable) }
    return Self.rewriteMetadata(of: target, with: mutable)
  }

  /// Losslessly removes in-file date/time fields from an encoded image while
  /// leaving pixels, colour profile, camera info, GPS and orientation intact
  /// (Hayn IMG-33: ExifTool reads no date in the output).
  static func stripDatesLossless(_ data: Data) -> Data? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
          let meta = CGImageSourceCopyMetadataAtIndex(source, 0, nil),
          let mutable = CGImageMetadataCreateMutableCopy(meta) else {
      return nil
    }
    Self.removeDateTags(mutable)
    return Self.rewriteMetadata(of: data, with: mutable)
  }

  /// Whether ImageIO decodes just a region of this source (JPEG and HEIC,
  /// measured in M-07), which the per-tile crops of HeicTilesNative need.
  static func decodesByRegion(_ source: CGImageSource) -> Bool {
    guard let uti = CGImageSourceGetType(source) as String? else { return false }
    return uti == "public.jpeg" || uti == "public.heic" || uti == "public.heif"
  }

  /// [data] with exactly [metadata] (not merged), pixels copied untouched.
  static func rewriteMetadata(of data: Data, with metadata: CGImageMetadata) -> Data? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
          let uti = CGImageSourceGetType(source) else { return nil }
    let out = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(out as CFMutableData, uti, 1, nil) else {
      return nil
    }
    let options: [CFString: Any] = [
      kCGImageDestinationMetadata: metadata,
      kCGImageDestinationMergeMetadata: false,
    ]
    var err: Unmanaged<CFError>?
    guard CGImageDestinationCopyImageSource(dest, source, options as CFDictionary, &err) else {
      NSLog("hayn/metadata: copy refused: %@", String(describing: err?.takeRetainedValue()))
      return nil
    }
    let result = out as Data
    return result.isEmpty ? nil : result
  }

  /// The capture and edit date/time tags, by their CGImageMetadata path (EXIF,
  /// TIFF, GPS, XMP and the IPTC dates Photoshop's XMP mirrors).
  static let datePaths = [
    "exif:DateTimeOriginal", "exif:DateTimeDigitized", "exif:SubsecTime",
    "exif:SubsecTimeOriginal", "exif:SubsecTimeDigitized", "exif:OffsetTime",
    "exif:OffsetTimeOriginal", "exif:OffsetTimeDigitized", "exifEX:OffsetTime",
    "exifEX:OffsetTimeOriginal", "exifEX:OffsetTimeDigitized", "exif:GPSDateStamp",
    "exif:GPSTimeStamp", "exif:GPSDateTime", "tiff:DateTime", "xmp:CreateDate",
    "xmp:ModifyDate", "xmp:MetadataDate", "photoshop:DateCreated",
  ]

  static func removeDateTags(_ metadata: CGMutableImageMetadata) {
    for path in datePaths {
      CGImageMetadataRemoveTagWithPath(metadata, nil, path as CFString)
    }
  }

  /// Strip in-file capture date/time fields across EXIF, TIFF, GPS, and IPTC
  /// so a re-dated copy isn't stamped with the original moment.
  static func removeDateTags(_ props: inout [CFString: Any]) {
    if var exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] {
      exif.removeValue(forKey: kCGImagePropertyExifDateTimeOriginal)
      exif.removeValue(forKey: kCGImagePropertyExifDateTimeDigitized)
      exif.removeValue(forKey: kCGImagePropertyExifSubsecTime)
      exif.removeValue(forKey: kCGImagePropertyExifSubsecTimeOriginal)
      exif.removeValue(forKey: kCGImagePropertyExifSubsecTimeDigitized)
      if #available(iOS 13.0, *) {
        exif.removeValue(forKey: kCGImagePropertyExifOffsetTime)
        exif.removeValue(forKey: kCGImagePropertyExifOffsetTimeOriginal)
        exif.removeValue(forKey: kCGImagePropertyExifOffsetTimeDigitized)
      }
      props[kCGImagePropertyExifDictionary] = exif
    }
    if var tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
      tiff.removeValue(forKey: kCGImagePropertyTIFFDateTime)
      props[kCGImagePropertyTIFFDictionary] = tiff
    }
    if var gps = props[kCGImagePropertyGPSDictionary] as? [CFString: Any] {
      gps.removeValue(forKey: kCGImagePropertyGPSDateStamp)
      gps.removeValue(forKey: kCGImagePropertyGPSTimeStamp)
      props[kCGImagePropertyGPSDictionary] = gps
    }
    if var iptc = props[kCGImagePropertyIPTCDictionary] as? [CFString: Any] {
      iptc.removeValue(forKey: kCGImagePropertyIPTCDateCreated)
      iptc.removeValue(forKey: kCGImagePropertyIPTCTimeCreated)
      iptc.removeValue(forKey: kCGImagePropertyIPTCDigitalCreationDate)
      iptc.removeValue(forKey: kCGImagePropertyIPTCDigitalCreationTime)
      props[kCGImagePropertyIPTCDictionary] = iptc
    }
  }

  /// Redraw an 8-bit image into a 16-bit-per-component RGB bitmap in its own
  /// RGB colour space (a P3 photo stays P3; non-RGB spaces like Grayscale or
  /// CMYK fall back to sRGB so Quartz accepts the RGB bitmap format), keeping
  /// an alpha channel if it has one, so ImageIO writes the HEIC at 10 bits.
  static func redraw16Bit(_ image: CGImage) -> CGImage? {
    let w = image.width, h = image.height
    let rgbSpace = (image.colorSpace?.model == .rgb ? image.colorSpace : nil)
      ?? CGColorSpace(name: CGColorSpace.sRGB)
    guard let space = rgbSpace else { return nil }
    let a = image.alphaInfo
    let hasAlpha = !(a == .none || a == .noneSkipFirst || a == .noneSkipLast)
    // 64 bpp, 16 bpc: one of Quartz's supported RGB formats.
    let bitmap = (hasAlpha
      ? CGImageAlphaInfo.premultipliedLast.rawValue
      : CGImageAlphaInfo.noneSkipLast.rawValue)
      | CGBitmapInfo.byteOrder16Little.rawValue
    guard let ctx = CGContext(
      data: nil, width: w, height: h, bitsPerComponent: 16,
      bytesPerRow: 0, space: space, bitmapInfo: bitmap) else {
      return nil
    }
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
    return ctx.makeImage()
  }

  /// Redraw a (possibly 10/16-bit) image into an 8-bit RGB bitmap while
  /// preserving its RGB colour space (e.g. Display P3 stays Display P3 instead
  /// of clamping to sRGB) and its alpha channel if present.
  static func redraw8Bit(_ image: CGImage) -> CGImage? {
    let w = image.width, h = image.height
    let rgbSpace = (image.colorSpace?.model == .rgb ? image.colorSpace : nil)
      ?? CGColorSpace(name: CGColorSpace.sRGB)
    guard let space = rgbSpace else { return nil }
    let a = image.alphaInfo
    let hasAlpha = !(a == .none || a == .noneSkipFirst || a == .noneSkipLast)
    let bitmap = hasAlpha
      ? CGImageAlphaInfo.premultipliedLast.rawValue
      : CGImageAlphaInfo.noneSkipLast.rawValue
    guard let ctx = CGContext(
      data: nil, width: w, height: h, bitsPerComponent: 8,
      bytesPerRow: 0, space: space, bitmapInfo: bitmap) else {
      return nil
    }
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
    return ctx.makeImage()
  }
}

/// Bakes an image's EXIF orientation INTO the pixels and writes a LOSSLESS PNG
/// carrying the corrected metadata (orientation = 1; capture date kept/stripped
/// per the toggle; camera/GPS per keepMetadata). Used for two cases where the
/// orientation TAG isn't honoured downstream, so the pixels themselves must be
/// upright:
///   • AVIF — flutter_avif otherwise double-rotates + mis-dates.
///   • PNG output — PNG viewers (incl. Skia, used by the in-app preview) ignore
///     EXIF orientation, so a tagged-but-unrotated PNG shows sideways.
/// PNG is lossless, so this never degrades the image (no quality hack).
private enum ImageBaker {
  static func bakeUprightPng(
    _ data: Data, keepMetadata: Bool, keepOriginalTime: Bool, toSdr: Bool,
    size: CGSize? = nil
  ) -> Data? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
          CGImageSourceGetCount(source) > 0,
          let image = SdrDecode.primary(source, toSdr: toSdr) else {
      NSLog("hayn/bake: decode failed")
      return nil
    }
    let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
      as? [CFString: Any]
    let orientation =
      (props?[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
    let upright: CGImage
    if let baked = Self.bake(image, exifOrientation: orientation, size: size) {
      upright = baked
    } else {
      NSLog("hayn/bake: orientation bake failed for ori\(orientation)")
      return nil
    }

    let out = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(
      out as CFMutableData, "public.png" as CFString, 1, nil
    ) else {
      NSLog("hayn/bake: png destination failed")
      return nil
    }
    var destProps: [CFString: Any] = [:]
    if keepMetadata, let p = props {
      for (k, v) in p { destProps[k] = v }
      if !keepOriginalTime { ImageEncoderNative.removeDateTags(&destProps) }
    }
    // Pixels are physically upright now → every orientation field must read 1.
    destProps[kCGImagePropertyOrientation] = 1
    if size != nil, var exif = destProps[kCGImagePropertyExifDictionary] as? [CFString: Any] {
      exif[kCGImagePropertyExifPixelXDimension] = upright.width
      exif[kCGImagePropertyExifPixelYDimension] = upright.height
      destProps[kCGImagePropertyExifDictionary] = exif
    }
    if var tiff = destProps[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
      tiff[kCGImagePropertyTIFFOrientation] = 1
      destProps[kCGImagePropertyTIFFDictionary] = tiff
    }
    CGImageDestinationAddImage(dest, upright, destProps as CFDictionary)
    guard CGImageDestinationFinalize(dest) else {
      NSLog("hayn/bake: finalize failed")
      return nil
    }
    let result = out as Data
    if result.isEmpty { return nil }
    NSLog("hayn/bake: ori\(orientation) meta:\(keepMetadata) "
      + "keepTime:\(keepOriginalTime) \(data.count) → \(result.count)")
    return result
  }

  /// Redraw applying the EXIF orientation in a Quartz context that preserves
  /// the image's RGB colour space (e.g. Display P3) and bit depth (8 or 16
  /// bpc) as well as any alpha channel. Non-RGB spaces fall back to sRGB.
  /// [size]: the upright size to draw it at, the image's own when nil.
  static func bake(_ image: CGImage, exifOrientation o: Int, size: CGSize? = nil) -> CGImage? {
    if o == 1 && size == nil { return image }
    let w = image.width
    let h = image.height
    let swap = (o >= 5 && o <= 8)
    let outW = swap ? h : w
    let outH = swap ? w : h
    let rgbSpace = (image.colorSpace?.model == .rgb ? image.colorSpace : nil)
      ?? CGColorSpace(name: CGColorSpace.sRGB)
    guard let space = rgbSpace else { return nil }
    let a = image.alphaInfo
    let hasAlpha = !(a == .none || a == .noneSkipFirst || a == .noneSkipLast)
    let deep = image.bitsPerComponent > 8
    let bpc = deep ? 16 : 8
    var bitmap = (hasAlpha
      ? CGImageAlphaInfo.premultipliedLast.rawValue
      : CGImageAlphaInfo.noneSkipLast.rawValue)
    if deep {
      bitmap |= CGBitmapInfo.byteOrder16Little.rawValue
    }
    guard let ctx = CGContext(
      data: nil, width: size.map { Int($0.width) } ?? outW,
      height: size.map { Int($0.height) } ?? outH, bitsPerComponent: bpc,
      bytesPerRow: 0, space: space, bitmapInfo: bitmap
    ) else {
      return nil
    }
    if let size = size {
      ctx.interpolationQuality = .high
      ctx.scaleBy(x: size.width / CGFloat(outW), y: size.height / CGFloat(outH))
    }
    let wf = CGFloat(w)
    let hf = CGFloat(h)
    let transform: CGAffineTransform
    switch o {
    case 2: // Flip horizontal
      transform = CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: wf, ty: 0)
    case 3: // Rotate 180
      transform = CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: wf, ty: hf)
    case 4: // Flip vertical
      transform = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: hf)
    case 5: // Transpose
      transform = CGAffineTransform(a: 0, b: -1, c: -1, d: 0, tx: hf, ty: wf)
    case 6: // Rotate 90 CW
      transform = CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: wf)
    case 7: // Transverse
      transform = CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0)
    case 8: // Rotate 90 CCW
      transform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: hf, ty: 0)
    default:
      transform = .identity
    }
    ctx.concatenate(transform)
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: wf, height: hf))
    return ctx.makeImage()
  }
}

/// Decodes the primary image. `toSdr` asks ImageIO for its SDR rendition
/// (tone-mapped PQ/HLG, or a gain-map image's SDR look), available from iOS 17.
/// The result is checked, not trusted: the iOS 26.3 simulator ignores the
/// request and returns PQ (macOS 15 honours it). Below iOS 17, or when the
/// request is ignored, a gain-map image still decodes its SDR base, but PQ/HLG
/// has no correct SDR rendition, so it returns nil rather than a mislabeled
/// image.
private enum SdrDecode {
  static func primary(_ source: CGImageSource, toSdr: Bool) -> CGImage? {
    guard toSdr else { return CGImageSourceCreateImageAtIndex(source, 0, nil) }
    var options: [CFString: Any] = [:]
    if #available(iOS 17.0, *) {
      options[kCGImageSourceDecodeRequest] = kCGImageSourceDecodeToSDR
    }
    guard let image = CGImageSourceCreateImageAtIndex(
      source, 0, options as CFDictionary) else {
      return nil
    }
    if let space = image.colorSpace, CGColorSpaceUsesITUR_2100TF(space) {
      NSLog("hayn/sdr: no SDR rendition for this PQ/HLG image")
      return nil
    }
    return image
  }
}

/// Read-only inspection of an image's real bit depth, alpha-channel presence and
/// HDR status — straight from ImageIO, so it's accurate for HEIC (which
/// package:image can't even decode). We report what the file ACTUALLY contains,
/// never a guess from the container type.
private enum ImageProbeNative {
  static func probe(_ data: Data) -> [String: Any]? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
          CGImageSourceGetCount(source) > 0,
          let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
            as? [CFString: Any] else {
      NSLog("hayn/probe: read failed")
      return nil
    }
    // 0 = not reported: unknown is not 8 (media rule; Hayn IMG-49).
    let depth = (props[kCGImagePropertyDepth] as? NSNumber)?.intValue ?? 0
    let decoded = CGImageSourceCreateImageAtIndex(source, 0, nil)
    // Some opaque files omit HasAlpha. A decoded image can establish absence;
    // a missing property plus a failed decode must stay unknown.
    let hasAlpha = (props[kCGImagePropertyHasAlpha] as? NSNumber)?.boolValue
      ?? decoded.map { image in
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: return false
        default: return true
        }
      }
    let colorModel = (props[kCGImagePropertyColorModel] as? String) ?? ""

    // HDR (dynamic range) is a gain map OR an HDR transfer function — NOT bit
    // depth. A 10-bit photo can be plain SDR, and an 8-bit photo can be HDR via
    // a gain map, so we never infer HDR from depth.
    var hasGainMap = false
    if #available(iOS 14.1, *) {
      hasGainMap = CGImageSourceCopyAuxiliaryDataInfoAtIndex(
        source, 0, kCGImageAuxiliaryDataTypeHDRGainMap) != nil
    }
    if !hasGainMap, #available(iOS 18.0, *) {
      hasGainMap = CGImageSourceCopyAuxiliaryDataInfoAtIndex(
        source, 0, kCGImageAuxiliaryDataTypeISOGainMap) != nil
    }
    var hdrTransfer = false
    if #available(iOS 14.0, *),
       let cs = decoded?.colorSpace {
      hdrTransfer = CGColorSpaceUsesITUR_2100TF(cs)
    }
    let isHdr = hasGainMap || hdrTransfer
    var result: [String: Any] = [
      "bitDepth": depth,
      "isHdr": isHdr,
      "colorModel": colorModel,
      "hasGainMap": hasGainMap,
    ]
    if let hasAlpha = hasAlpha { result["hasAlpha"] = hasAlpha }
    // The transfer is only known when the primary decoded.
    if decoded != nil { result["hdrTransfer"] = hdrTransfer }
    return result
  }
}

/// Resolves PhotoKit asset byte sizes WITHOUT exporting the file. There's no
/// public API for an asset's file size, but `PHAssetResource` exposes it via
/// the `fileSize` key (read with KVC) — orders of magnitude cheaper than
/// requesting the data just to measure its length. Kept inline in this file so
/// no extra source needs registering in the Xcode target.
private enum MediaSizeResolver {
  /// The first 256 bytes of each photo's own file, without the rest and never
  /// from iCloud; one that cannot be read is left out.
  static func heads(_ ids: [String]) -> [String: FlutterStandardTypedData] {
    var out = [String: FlutterStandardTypedData]()
    let options = PHAssetResourceRequestOptions()
    options.isNetworkAccessAllowed = false
    let manager = PHAssetResourceManager.default()
    PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil).enumerateObjects { asset, _, _ in
      guard let resource = PHAssetResource.assetResources(for: asset).first(where: { $0.type == .photo })
      else { return }
      let lock = NSLock()
      var head = Data()
      let done = DispatchSemaphore(value: 0)
      let request = manager.requestData(for: resource, options: options) { chunk in
        lock.lock()
        defer { lock.unlock() }
        guard head.count < 256 else { return }
        head.append(chunk.prefix(256 - head.count))
        if head.count >= 256 { done.signal() }
      } completionHandler: { _ in
        done.signal()
      }
      _ = done.wait(timeout: .now() + 5)
      manager.cancelDataRequest(request)
      lock.lock()
      defer { lock.unlock() }
      if !head.isEmpty { out[asset.localIdentifier] = FlutterStandardTypedData(bytes: Data(head)) }
    }
    return out
  }

  static func resolve(_ ids: [String]) -> [String: Int] {
    var out = [String: Int]()
    if ids.isEmpty { return out }

    // photo_manager asset ids on iOS are PHAsset localIdentifiers.
    let fetched = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
    fetched.enumerateObjects { asset, _, _ in
      let resources = PHAssetResource.assetResources(for: asset)
      let primary = resources.first {
        $0.type == .photo || $0.type == .video || $0.type == .audio
      } ?? resources.first

      // KVC on a key Apple could remove raises NSUnknownKeyException, which
      // Swift cannot catch: ask first, and a missing size is just unknown
      // (Hayn RUN-12).
      guard let resource = primary,
            resource.responds(to: NSSelectorFromString("fileSize")),
            let value = resource.value(forKey: "fileSize") as? NSNumber else {
        return
      }
      let bytes = value.int64Value
      if bytes > 0 {
        out[asset.localIdentifier] = Int(bytes)
      }
    }
    return out
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// OrientationMath — shared dihedral-group (D4) EXIF orientation arithmetic for
// tiled region reading, bounded-memory cropping, and tiled HEIC encoding.
// ─────────────────────────────────────────────────────────────────────────────
private enum OrientationMath {
  /// 2x2 signed permutation matrix acting on top-left image coords (x right, y down).
  static func matrix(_ o: Int) -> (Int, Int, Int, Int) {
    switch o {
    case 2: return (-1, 0, 0, 1)
    case 3: return (-1, 0, 0, -1)
    case 4: return (1, 0, 0, -1)
    case 5: return (0, 1, 1, 0)
    case 6: return (0, -1, 1, 0)
    case 7: return (0, -1, -1, 0)
    case 8: return (0, 1, -1, 0)
    default: return (1, 0, 0, 1)
    }
  }

  static func fromMatrix(_ m: (Int, Int, Int, Int)) -> Int {
    for o in 1...8 {
      let c = matrix(o)
      if c.0 == m.0 && c.1 == m.1 && c.2 == m.2 && c.3 == m.3 { return o }
    }
    return 1
  }

  static func mul(_ a: (Int, Int, Int, Int), _ b: (Int, Int, Int, Int)) -> (Int, Int, Int, Int) {
    return (
      a.0 * b.0 + a.1 * b.2,
      a.0 * b.1 + a.1 * b.3,
      a.2 * b.0 + a.3 * b.2,
      a.2 * b.1 + a.3 * b.3
    )
  }

  /// Composes source EXIF orientation followed by CW quarter-turns, then flipH, then flipV
  /// (exact same order as ImageCropTask.transformRgba).
  static func compose(src: Int, rotCw: Int, flipH: Bool, flipV: Bool) -> Int {
    var m = matrix(src)
    let r = ((rotCw % 4) + 4) % 4
    let rotMat: (Int, Int, Int, Int)
    switch r {
    case 1: rotMat = (0, -1, 1, 0)
    case 2: rotMat = (-1, 0, 0, -1)
    case 3: rotMat = (0, 1, -1, 0)
    default: rotMat = (1, 0, 0, 1)
    }
    m = mul(rotMat, m)
    if flipH { m = mul((-1, 0, 0, 1), m) }
    if flipV { m = mul((1, 0, 0, -1), m) }
    return fromMatrix(m)
  }

  /// Maps an upright rectangle [l, t, r, b) back to stored-pixel coordinates.
  static func storedRect(
    orientation: Int, storedW: Int, storedH: Int,
    l: Int, t: Int, r: Int, b: Int
  ) -> (Int, Int, Int, Int) {
    let w = storedW, h = storedH
    switch orientation {
    case 2: return (w - r, t, w - l, b)
    case 3: return (w - r, h - b, w - l, h - t)
    case 4: return (l, h - b, r, h - t)
    case 5: return (t, l, b, r)
    case 6: return (t, h - r, b, h - l)
    case 7: return (w - b, h - r, w - t, h - l)
    case 8: return (w - b, l, w - t, r)
    default: return (l, t, r, b)
    }
  }

  /// Decomposes EXIF orientation into (horizontalMirrorFirst, irotCCWAngle) where
  /// irotCCWAngle is 0 (none), 1 (90 CCW / 270 CW), 2 (180), or 3 (270 CCW / 90 CW).
  static func mirrorAndIrot(_ o: Int) -> (Bool, UInt8) {
    switch o {
    case 2: return (true, 0)
    case 3: return (false, 2)
    case 4: return (true, 2)
    case 5: return (true, 1)
    case 6: return (false, 3)
    case 7: return (true, 3)
    case 8: return (false, 1)
    default: return (false, 0)
    }
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// RegionDecodersNative — iOS tiled region reader for JPEG and HEIC (PERF-03,
// docs/23-LARGE-IMAGES.md §4). Uses lazy CGImageSource + cropping(to:) for
// sample == 1 and kCGImageSourceSubsampleFactor for coarse levels, rendering
// colour-managed sRGB premultiplied RGBA8 tiles matching RegionDecoders.kt.
// ─────────────────────────────────────────────────────────────────────────────
private enum RegionDecodersNative {
  private static let maxOpen = 6
  private static let lock = NSLock()
  private static var entries: [Int: Entry] = [:]
  private static var order: [Int] = []
  private static var nextId = 1

  private final class Entry {
    let path: String
    let source: CGImageSource
    let isHeic: Bool
    let storedW: Int
    let storedH: Int
    let orientation: Int
    let atOnce: Bool
    var width: Int { (5...8).contains(orientation) ? storedH : storedW }
    var height: Int { (5...8).contains(orientation) ? storedW : storedH }

    let decodeLock = NSLock()
    var fullImage: CGImage?
    var fullDraws = 0
    var subsampled: [Int: CGImage] = [:]
    var closed = false
    // Draws in flight outside decodeLock: the backing file goes only when
    // none is reading it (Hayn RUN-15).
    var drawing = 0

    init(path: String, source: CGImageSource, isHeic: Bool,
         storedW: Int, storedH: Int, orientation: Int, atOnce: Bool) {
      self.path = path
      self.source = source
      self.isHeic = isHeic
      self.storedW = storedW
      self.storedH = storedH
      self.orientation = orientation
      self.atOnce = atOnce
    }

    func lazyFull() -> CGImage? {
      if atOnce {
        if fullImage == nil { fullImage = decoded() }
        return fullImage
      }
      if isHeic && fullDraws >= 16 {
        fullImage = nil
        fullDraws = 0
      }
      if fullImage == nil {
        let opts: [CFString: Any] = [
          kCGImageSourceShouldCache: false,
          kCGImageSourceShouldCacheImmediately: false,
        ]
        fullImage = CGImageSourceCreateImageAtIndex(source, 0, opts as CFDictionary)
      }
      fullDraws += 1
      return fullImage
    }

    /// All its pixels, 4 bytes each. Each crop of a lazy image decodes its
    /// tiles again, whatever ShouldCache says: 12 bands take 2 to 4 times as
    /// long as this (EXP-052).
    private func decoded() -> CGImage? {
      let opts = [kCGImageSourceShouldCache: false] as CFDictionary
      guard let image = CGImageSourceCreateImageAtIndex(source, 0, opts),
            let srgb = CGColorSpace(name: CGColorSpace.sRGB),
            let ctx = CGContext(
              data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
              bytesPerRow: image.width * 4, space: srgb,
              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
      else { return nil }
      ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
      return ctx.makeImage()
    }

    func lazySubsampled(_ factor: Int) -> CGImage? {
      let f = factor >= 8 ? 8 : (factor >= 4 ? 4 : 2)
      if let cached = subsampled[f] { return cached }
      // A sampled level is drawn once per row: uncached, each draw decoded
      // the whole level again. Factors 4 and 8 are small enough to keep
      // (≤ 50 MB at 200 MP); factor 2 (about 200 MB) is not (RUN-15).
      let opts: [CFString: Any] = [
        kCGImageSourceShouldCache: f >= 4,
        kCGImageSourceShouldCacheImmediately: f >= 4,
        kCGImageSourceSubsampleFactor: f,
      ]
      guard let img = CGImageSourceCreateImageAtIndex(source, 0, opts as CFDictionary) else {
        return nil
      }
      subsampled[f] = img
      return img
    }

    func release() {
      decodeLock.lock()
      closed = true
      fullImage = nil
      subsampled.removeAll()
      let idle = drawing == 0
      decodeLock.unlock()
      if idle { try? FileManager.default.removeItem(atPath: path) }
    }

    /// A draw ended; the last one out after a close removes the file.
    func endDraw() {
      decodeLock.lock()
      drawing -= 1
      let remove = closed && drawing == 0
      decodeLock.unlock()
      if remove { try? FileManager.default.removeItem(atPath: path) }
    }
  }

  static func open(path: String, orientation: Int, atOnce: Bool) -> [String: Any]? {
    let url = URL(fileURLWithPath: path)
    let opts: [CFString: Any] = [kCGImageSourceShouldCache: false]
    guard let src = CGImageSourceCreateWithURL(url as CFURL, opts as CFDictionary),
          CGImageSourceGetCount(src) > 0,
          let uti = CGImageSourceGetType(src) as String? else {
      try? FileManager.default.removeItem(atPath: path)
      return nil
    }
    let lower = uti.lowercased()
    let isJpeg = lower == "public.jpeg"
    let isHeic = lower == "public.heic" || lower == "public.heif"
    // Only JPEG and HEIC support true bounded-memory random-access region crops
    // on ImageIO (docs/23-LARGE-IMAGES.md §4).
    guard isJpeg || isHeic,
          let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
          let pw = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
          let ph = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
          pw > 0 && ph > 0 else {
      try? FileManager.default.removeItem(atPath: path)
      return nil
    }
    let propsOri = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
    let ori = (1...8).contains(orientation) ? orientation : propsOri
    let entry = Entry(
      path: path, source: src, isHeic: isHeic,
      storedW: pw, storedH: ph, orientation: ori,
      atOnce: atOnce && isHeic && pw * ph <= 24 << 20)

    var stale: [Entry] = []
    let id: Int
    lock.lock()
    id = nextId
    nextId += 1
    entries[id] = entry
    order.append(id)
    while order.count > maxOpen {
      let oldId = order.removeFirst()
      if let old = entries.removeValue(forKey: oldId) {
        stale.append(old)
      }
    }
    lock.unlock()
    stale.forEach { $0.release() }
    return ["id": id, "width": entry.width, "height": entry.height]
  }

  static func close(id: Int) {
    lock.lock()
    let entry = entries.removeValue(forKey: id)
    if let idx = order.firstIndex(of: id) { order.remove(at: idx) }
    lock.unlock()
    entry?.release()
  }

  static func tiles(
    id: Int, left: Int, top: Int, right: Int, bottom: Int,
    cuts: [Int], sample: Int
  ) -> [[String: Any]]? {
    lock.lock()
    let entry = entries[id]
    lock.unlock()
    guard let entry = entry else { return nil }

    let l = max(0, min(left, entry.width))
    let t = max(0, min(top, entry.height))
    let r = max(l, min(right, entry.width))
    let b = max(t, min(bottom, entry.height))
    if r <= l || b <= t { return nil }
    let s = max(1, sample)

    let (sl, st, sr, sb) = OrientationMath.storedRect(
      orientation: entry.orientation, storedW: entry.storedW, storedH: entry.storedH,
      l: l, t: t, r: r, b: b)

    entry.decodeLock.lock()
    if entry.closed {
      entry.decodeLock.unlock()
      return nil
    }
    let cropped: CGImage?
    if s == 1 {
      let rect = CGRect(x: sl, y: st, width: sr - sl, height: sb - st)
      cropped = entry.lazyFull()?.cropping(to: rect)
    } else if let sub = entry.lazySubsampled(s) {
      let sx = Double(sub.width) / Double(entry.storedW)
      let sy = Double(sub.height) / Double(entry.storedH)
      let cl = max(0, min(Int(floor(Double(sl) * sx)), sub.width - 1))
      let ct = max(0, min(Int(floor(Double(st) * sy)), sub.height - 1))
      let cr = max(cl + 1, min(Int(ceil(Double(sr) * sx)), sub.width))
      let cb = max(ct + 1, min(Int(ceil(Double(sb) * sy)), sub.height))
      cropped = sub.cropping(to: CGRect(x: cl, y: ct, width: cr - cl, height: cb - ct))
    } else {
      cropped = nil
    }
    if cropped != nil { entry.drawing += 1 }
    entry.decodeLock.unlock()

    guard let piece = cropped else { return nil }
    defer { entry.endDraw() }
    let outW = max(1, (r - l) / s)
    let outH = max(1, (b - t) / s)
    guard let srgb = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
    var rowPixels = [UInt8](repeating: 0, count: outW * outH * 4)
    guard let ctx = CGContext(
      data: &rowPixels, width: outW, height: outH, bitsPerComponent: 8,
      bytesPerRow: outW * 4, space: srgb,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { return nil }

    let swapped = (5...8).contains(entry.orientation)
    let drawW = CGFloat(swapped ? outH : outW)
    let drawH = CGFloat(swapped ? outW : outH)
    let xform: CGAffineTransform
    switch entry.orientation {
    case 2: xform = CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: drawW, ty: 0)
    case 3: xform = CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: drawW, ty: drawH)
    case 4: xform = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: drawH)
    case 5: xform = CGAffineTransform(a: 0, b: -1, c: -1, d: 0, tx: drawH, ty: drawW)
    case 6: xform = CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: drawW)
    case 7: xform = CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0)
    case 8: xform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: drawH, ty: 0)
    default: xform = .identity
    }
    ctx.concatenate(xform)
    ctx.interpolationQuality = .medium
    ctx.draw(piece, in: CGRect(x: 0, y: 0, width: drawW, height: drawH))

    let innerCuts = cuts.filter { $0 > l && $0 < r }
    var edges = [0]
    for c in innerCuts {
      edges.append(max(0, min((c - l) / s, outW)))
    }
    edges.append(outW)

    var result: [[String: Any]] = []
    result.reserveCapacity(edges.count - 1)
    let rowStride = outW * 4
    for i in 0..<(edges.count - 1) {
      let x0 = edges[i]
      let x1 = edges[i + 1]
      let sx = x1 > x0 ? x0 : max(0, outW - 1)
      let sw = min(outW - sx, max(1, x1 - sx))
      var tileBuf = Data(count: sw * outH * 4)
      tileBuf.withUnsafeMutableBytes { dstRaw in
        let dst = dstRaw.bindMemory(to: UInt8.self).baseAddress!
        rowPixels.withUnsafeBytes { srcRaw in
          let src = srcRaw.bindMemory(to: UInt8.self).baseAddress!
          let copyBytes = sw * 4
          for y in 0..<outH {
            memcpy(dst + y * copyBytes, src + y * rowStride + sx * 4, copyBytes)
          }
        }
      }
      result.append([
        "width": sw,
        "height": outH,
        "pixels": FlutterStandardTypedData(bytes: tileBuf),
      ])
    }
    return result
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// ImageRows — an image's rows from DarkLib, top to bottom, as RGBA
// (native/darklib/src/rows_ffi.rs), and as the tiles HeicTilesNative asks for.
// ─────────────────────────────────────────────────────────────────────────────
private final class ImageRows {
  private typealias Size = UnsafeMutablePointer<UInt32>
  private typealias OpenPng = @convention(c) (
    UnsafePointer<CChar>, Size, Size
  ) -> OpaquePointer?
  private typealias OpenJpeg = @convention(c) (
    UnsafeRawPointer, Int, Size, Size
  ) -> OpaquePointer?
  private typealias Read = @convention(c) (
    OpaquePointer, UnsafeMutableRawPointer, Int
  ) -> Bool
  private typealias Close = @convention(c) (OpaquePointer) -> Void

  /// DarkLib is linked by its plugin, not by Runner: its functions are found
  /// by name, as Dart finds them.
  private static func function<T>(_ name: String, as type: T.Type) -> T? {
    let everywhere = UnsafeMutableRawPointer(bitPattern: -2)  // RTLD_DEFAULT
    return dlsym(everywhere, name).map { unsafeBitCast($0, to: type) }
  }

  private static let openPng = function("darklib_png_rows_open", as: OpenPng.self)
  private static let openJpeg = function("darklib_jpeg_rows_open", as: OpenJpeg.self)
  private static let read = function("darklib_rows_read", as: Read.self)
  private static let close = function("darklib_rows_close", as: Close.self)

  private let rows: OpaquePointer
  let width: Int
  let height: Int

  private init?(_ open: (Size, Size) -> OpaquePointer?) {
    var w: UInt32 = 0
    var h: UInt32 = 0
    guard Self.read != nil, Self.close != nil, let rows = open(&w, &h) else { return nil }
    self.rows = rows
    width = Int(w)
    height = Int(h)
  }

  /// The opaque PNG file at [path].
  convenience init?(png path: String) {
    self.init { w, h in Self.openPng?(path, w, h) }
  }

  /// A JPEG that ImageIO decodes from its start for every part it is asked for
  /// (IMG-77), its rows as stored. Nil for one with restart markers, and for
  /// the codings DarkLib does not read by rows, such as progressive.
  convenience init?(jpeg data: Data) {
    self.init { w, h in
      data.withUnsafeBytes { bytes in
        bytes.baseAddress.flatMap { Self.openJpeg?($0, bytes.count, w, h) }
      }
    }
  }

  deinit { Self.close?(rows) }

  /// Fills [count] bytes, whole RGBA rows, with the next ones.
  func next(_ bytes: UnsafeMutableRawPointer, _ count: Int) -> Bool {
    Self.read?(rows, bytes, count) ?? false
  }

  static func image(
    _ provider: CGDataProvider, width: Int, height: Int, space: CGColorSpace
  ) -> CGImage? {
    CGImage(
      width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
      bytesPerRow: width * 4, space: space,
      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
      provider: provider, decode: nil, shouldInterpolate: false,
      intent: .defaultIntent)
  }

  /// The tiles of the picture that starts at ([left], [top]) here, for
  /// `HeicTilesNative.encode`, which asks for them a row at a time from the
  /// top: that row is all that is held.
  func tiles(left: Int = 0, top: Int = 0, space: CGColorSpace) -> (Int, CGRect) -> CGImage? {
    var band: CGImage?
    var at = -1
    var above = top
    return { [self] row, tile in
      if row != at {
        band = nil  // before the next is read: two would be held
        var bytes = Data(count: width * 4 * Int(tile.height))
        let read = bytes.withUnsafeMutableBytes { buffer -> Bool in
          let stride = width * 4
          while above > 0 {
            let skipped = min(above, buffer.count / stride)
            guard next(buffer.baseAddress!, skipped * stride) else { return false }
            above -= skipped
          }
          return next(buffer.baseAddress!, buffer.count)
        }
        guard read, let provider = CGDataProvider(data: bytes as CFData) else { return nil }
        band = Self.image(provider, width: width, height: Int(tile.height), space: space)
        at = row
      }
      return band?.cropping(to: tile.offsetBy(dx: CGFloat(left), dy: -tile.minY))
    }
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// PngFileEncoder — a PNG file as HEIC or JPEG without decoding it whole
// (IMG-75): the enlarged picture of a photo above the upscale's limit. DarkLib
// reads its rows (ImageRows). ImageIO takes them one after
// another for JPEG; for HEIC it asks for all of them at once (961 MB for
// 195 MP on macOS), so those go to the HEVC tiles.
// ─────────────────────────────────────────────────────────────────────────────
private enum PngFileEncoder {
  static func encode(path: String, format: String, quality: Int, tenBit: Bool) -> Data? {
    guard let png = ImageRows(png: path) else {
      NSLog("hayn/png-file: not read by rows")
      return nil
    }
    let lazyOpts = [kCGImageSourceShouldCache: false] as CFDictionary
    // From the header: nothing is decoded for it.
    let header = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, lazyOpts)
      .flatMap { CGImageSourceCreateImageAtIndex($0, 0, lazyOpts) }
    let space = header?.colorSpace.flatMap { $0.model == .rgb ? $0 : nil }
      ?? CGColorSpace(name: CGColorSpace.sRGB)!
    return format == "heic"
      ? HeicTilesNative.encode(
        width: png.width, height: png.height, colorSpace: space,
        orientation: 1, quality: quality, tenBit: tenBit, tile: png.tiles(space: space))
      : jpeg(png, space, quality: quality)
  }

  /// The rows as the byte stream ImageIO reads.
  private final class Stream {
    let png: ImageRows
    var row: [UInt8]
    /// Bytes of [row] given already.
    var used: Int
    var left: Int
    var failed = false
    /// Rewound: the rows are read once, so asking again is a failure, not a
    /// picture of whatever is left.
    var over = false

    init(_ png: ImageRows) {
      self.png = png
      row = [UInt8](repeating: 0, count: png.width * 4)
      used = row.count
      left = png.height
    }

    func give(_ to: UnsafeMutableRawPointer, _ count: Int) -> Int {
      if over { failed = true }
      var given = 0
      while given < count, !failed {
        if used == row.count {
          guard left > 0 else { break }
          guard row.withUnsafeMutableBytes({ png.next($0.baseAddress!, $0.count) }) else {
            failed = true
            break
          }
          left -= 1
          used = 0
        }
        let part = min(count - given, row.count - used)
        row.withUnsafeBytes { bytes in
          (to + given).copyMemory(from: bytes.baseAddress! + used, byteCount: part)
        }
        used += part
        given += part
      }
      return given
    }
  }

  private static func jpeg(_ png: ImageRows, _ space: CGColorSpace, quality: Int) -> Data? {
    let stream = Stream(png)
    var callbacks = CGDataProviderSequentialCallbacks(
      version: 0,
      getBytes: { info, bytes, count in
        Unmanaged<Stream>.fromOpaque(info!).takeUnretainedValue().give(bytes, count)
      },
      skipForward: { info, count in
        let stream = Unmanaged<Stream>.fromOpaque(info!).takeUnretainedValue()
        var rest = Int(count)
        var bin = [UInt8](repeating: 0, count: 1 << 16)
        while rest > 0 {
          let given = bin.withUnsafeMutableBytes {
            stream.give($0.baseAddress!, min(rest, $0.count))
          }
          if given == 0 { break }
          rest -= given
        }
        return count - off_t(rest)
      },
      rewind: { info in
        // ImageIO also rewinds when it is done.
        let stream = Unmanaged<Stream>.fromOpaque(info!).takeUnretainedValue()
        stream.over = stream.left < stream.png.height
      },
      releaseInfo: { info in Unmanaged<Stream>.fromOpaque(info!).release() })
    let out = NSMutableData()
    guard let provider = CGDataProvider(
            sequentialInfo: Unmanaged.passRetained(stream).toOpaque(), callbacks: &callbacks),
          let picture = ImageRows.image(provider, width: png.width, height: png.height, space: space),
          let dest = CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil)
    else { return nil }
    let options = [
      kCGImageDestinationLossyCompressionQuality: max(0.0, min(1.0, Double(quality) / 100.0))
    ]
    CGImageDestinationAddImage(dest, picture, options as CFDictionary)
    guard CGImageDestinationFinalize(dest), !stream.failed, stream.left == 0 else {
      NSLog("hayn/png-file: jpeg failed")
      return nil
    }
    return out as Data
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// HeicTilesNative — bounded-memory 512×512 VideoToolbox HEVC tiled encoder +
// ISO/IEC 23008-12 HEIF `grid` muxer for iOS (RUN-01 / M-09). Encodes 8-bit
// (Main) or 10-bit (Main10, P010) HEIC at any size up to 200 MP with ~60–150 MB
// peak RAM, supporting an optional stored-pixel crop rectangle and orientation
// (`irot` + per-band horizontal mirror).
// ─────────────────────────────────────────────────────────────────────────────
private enum HeicTilesNative {
  private static let tileSize = 512
  private static let maxGrid = 256

  private static func appendBE16(_ d: inout Data, _ v: UInt16) {
    withUnsafeBytes(of: v.bigEndian) { d.append(contentsOf: $0) }
  }
  private static func appendBE32(_ d: inout Data, _ v: UInt32) {
    withUnsafeBytes(of: v.bigEndian) { d.append(contentsOf: $0) }
  }
  private static func box(_ type: String, _ payload: Data) -> Data {
    var d = Data(capacity: 8 + payload.count)
    appendBE32(&d, UInt32(8 + payload.count))
    d.append(contentsOf: type.utf8)
    d.append(payload)
    return d
  }
  private static func fullBox(
    _ type: String, version: UInt8 = 0, flags: UInt32 = 0, _ payload: Data
  ) -> Data {
    var body = Data(capacity: 4 + payload.count)
    appendBE32(&body, (UInt32(version) << 24) | (flags & 0x00FFFFFF))
    body.append(payload)
    return box(type, body)
  }

  /// [data] is what [source] reads.
  static func encode(
    data: Data,
    source: CGImageSource,
    srcProps: [CFString: Any]?,
    cropRect: CGRect?,
    orientation: Int,
    quality: Int,
    tenBit: Bool
  ) -> Data? {
    let lazyOpts: [CFString: Any] = [
      kCGImageSourceShouldCache: false,
      kCGImageSourceShouldCacheImmediately: false,
    ]
    guard var fullImg = CGImageSourceCreateImageAtIndex(source, 0, lazyOpts as CFDictionary) else {
      return nil
    }
    let uti = (CGImageSourceGetType(source) as String?)?.lowercased() ?? ""
    let isHeicSrc = uti == "public.heic" || uti == "public.heif"

    let fullW = fullImg.width
    let fullH = fullImg.height
    let rx: Int, ry: Int, w: Int, h: Int
    if let r = cropRect {
      rx = max(0, min(Int(r.origin.x.rounded()), fullW - 1))
      ry = max(0, min(Int(r.origin.y.rounded()), fullH - 1))
      w = max(1, min(Int(r.size.width.rounded()), fullW - rx))
      h = max(1, min(Int(r.size.height.rounded()), fullH - ry))
    } else {
      rx = 0; ry = 0; w = fullW; h = fullH
    }
    let rgb = fullImg.colorSpace.flatMap { $0.model == .rgb ? $0 : nil }
    // A grey JPEG's rows would need its own space: ImageIO converts it.
    if uti == "public.jpeg", let rgb = rgb, let rows = ImageRows(jpeg: data),
       rows.width == fullW, rows.height == fullH,
       let out = encode(
         width: w, height: h, colorSpace: rgb, orientation: orientation,
         quality: quality, tenBit: tenBit,
         tile: rows.tiles(left: rx, top: ry, space: rgb)) {
      return out
    }
    let cs = rgb ?? CGColorSpace(name: CGColorSpace.sRGB)!
    return encode(
      width: w, height: h, colorSpace: cs, orientation: orientation,
      quality: quality, tenBit: tenBit
    ) { row, tile in
      // Periodically refresh lazy HEIC CGImage so ImageIO's tile cache stays flat.
      if isHeicSrc && tile.minX == 0 && row > 0 && row % 4 == 0 {
        if let fresh = CGImageSourceCreateImageAtIndex(source, 0, lazyOpts as CFDictionary) {
          fullImg = fresh
        }
      }
      return fullImg.cropping(to: tile.offsetBy(dx: CGFloat(rx), dy: CGFloat(ry)))
    }
  }

  /// The tiles [tile] gives, row by row from the top: called with the row of
  /// tiles and the rectangle inside the [width]×[height] image.
  static func encode(
    width w: Int, height h: Int, colorSpace cs: CGColorSpace,
    orientation: Int, quality: Int, tenBit: Bool,
    tile: (Int, CGRect) -> CGImage?
  ) -> Data? {
    let cols = (w + tileSize - 1) / tileSize
    let rows = (h + tileSize - 1) / tileSize
    if w < 1 || h < 1 || rows > maxGrid || cols > maxGrid || w > 65535 || h > 65535 {
      return nil
    }

    let icc = cs.copyICCData() as Data?
    let (mirror, irotAngle) = OrientationMath.mirrorAndIrot(orientation)

    var sessOpt: VTCompressionSession?
    guard VTCompressionSessionCreate(
      allocator: kCFAllocatorDefault,
      width: Int32(tileSize), height: Int32(tileSize),
      codecType: kCMVideoCodecType_HEVC,
      encoderSpecification: nil, imageBufferAttributes: nil,
      compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
      compressionSessionOut: &sessOpt
    ) == noErr, let session = sessOpt else { return nil }
    defer { VTCompressionSessionInvalidate(session) }

    let profile: CFString = tenBit
      ? kVTProfileLevel_HEVC_Main10_AutoLevel
      : kVTProfileLevel_HEVC_Main_AutoLevel
    let q = max(0.05, min(1.0, Double(quality) / 100.0))
    // The profile decides the depth the container claims: a rejected Main10
    // (or quality) is a failed encode, not an 8-bit stream labelled 10-bit
    // (Hayn IMG-48).
    guard VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: profile) == noErr,
          VTSessionSetProperty(session, key: kVTCompressionPropertyKey_Quality, value: NSNumber(value: q)) == noErr
    else {
      NSLog("hayn/heic-tiles: profile or quality refused (tenBit \(tenBit))")
      return nil
    }
    VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: 1))
    VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
    VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ColorPrimaries, value: kCVImageBufferColorPrimaries_ITU_R_709_2)
    VTSessionSetProperty(session, key: kVTCompressionPropertyKey_TransferFunction, value: kCVImageBufferTransferFunction_ITU_R_709_2)
    VTSessionSetProperty(session, key: kVTCompressionPropertyKey_YCbCrMatrix, value: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
    guard VTCompressionSessionPrepareToEncodeFrames(session) == noErr else { return nil }

    let pixFmt: OSType = tenBit
      ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
      : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    var pbOpt: CVPixelBuffer?
    guard CVPixelBufferCreate(
      kCFAllocatorDefault, tileSize, tileSize, pixFmt, nil, &pbOpt
    ) == kCVReturnSuccess, let pixelBuffer = pbOpt else { return nil }

    var rgba16 = tenBit ? [UInt16](repeating: 0, count: tileSize * tileSize * 4) : []
    var rgba8 = tenBit ? [] : [UInt8](repeating: 0, count: tileSize * tileSize * 4)

    var tiles: [Data] = []
    tiles.reserveCapacity(rows * cols)
    var hvccData: Data?
    var pts: Int64 = 0

    for row in 0..<rows {
      let ty = row * tileSize
      let th = min(tileSize, h - ty)
      for col in 0..<cols {
        // When mirroring horizontally, walk columns from right to left and flip each tile.
        let srcColX: Int
        let tw: Int
        if mirror {
          let dstRight = min(w, (col + 1) * tileSize)
          let dstLeft = col * tileSize
          tw = dstRight - dstLeft
          srcColX = w - dstRight
        } else {
          srcColX = col * tileSize
          tw = min(tileSize, w - srcColX)
        }
        guard let tileImg = tile(
          row, CGRect(x: srcColX, y: ty, width: tw, height: th)
        ) else { return nil }

        if tenBit {
          guard fillP010(
            tileImg, tw: tw, th: th, mirror: mirror, cs: cs,
            scratch: &rgba16, pixelBuffer: pixelBuffer
          ) else { return nil }
        } else {
          guard fillNV12(
            tileImg, tw: tw, th: th, mirror: mirror, cs: cs,
            scratch: &rgba8, pixelBuffer: pixelBuffer
          ) else { return nil }
        }

        var encoded: Data?
        var gotHvcc: Data?
        let sema = DispatchSemaphore(value: 0)
        let st = VTCompressionSessionEncodeFrame(
          session, imageBuffer: pixelBuffer,
          presentationTimeStamp: CMTime(value: pts, timescale: 1), duration: .invalid,
          frameProperties: [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary,
          infoFlagsOut: nil
        ) { status, _, sampleBuffer in
          defer { sema.signal() }
          guard status == noErr, let sb = sampleBuffer,
                let block = CMSampleBufferGetDataBuffer(sb) else { return }
          // A block buffer need not be contiguous: copy through CoreMedia,
          // which walks its segments, rather than read `totalLength` bytes
          // from the first one (Hayn RUN-13).
          let len = CMBlockBufferGetDataLength(block)
          var bytes = Data(count: len)
          let status = bytes.withUnsafeMutableBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferCopyDataBytes(
              block, atOffset: 0, dataLength: len, destination: base)
          }
          if status == kCMBlockBufferNoErr, len > 0 {
            encoded = bytes
          }
          if hvccData == nil,
             let fmt = CMSampleBufferGetFormatDescription(sb),
             let atoms = CMFormatDescriptionGetExtension(
               fmt, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms
             ) as? [String: Any],
             let hvcc = atoms["hvcC"] as? Data {
            gotHvcc = hvcc
          }
        }
        guard st == noErr else { return nil }
        VTCompressionSessionCompleteFrames(
          session, untilPresentationTimeStamp: CMTime(value: pts, timescale: 1))
        sema.wait()
        guard let tileBytes = encoded else { return nil }
        tiles.append(tileBytes)
        if hvccData == nil, let h = gotHvcc { hvccData = h }
        pts += 1
      }
    }

    guard let hvcc = hvccData else { return nil }
    // hvcC byte 17: bitDepthLumaMinus8 in its low 3 bits. The stream's depth
    // must be the one `pixi` will claim (IMG-48).
    guard hvcc.count > 17, Int(hvcc[hvcc.startIndex + 17] & 0x07) + 8 == (tenBit ? 10 : 8) else {
      NSLog("hayn/heic-tiles: stream depth differs from the requested \(tenBit ? 10 : 8)")
      return nil
    }
    return assembleGridHeic(
      tiles: tiles, hvcc: hvcc, width: w, height: h,
      rows: rows, cols: cols, bitDepth: tenBit ? 10 : 8,
      icc: icc, irotAngle: irotAngle)
  }

  /// Fast fixed-point BT.709 limited-range RGBA16 → P010 conversion.
  private static func fillP010(
    _ tileImg: CGImage, tw: Int, th: Int, mirror: Bool, cs: CGColorSpace,
    scratch rgba: inout [UInt16], pixelBuffer: CVPixelBuffer
  ) -> Bool {
    let ts = tileSize
    let ok = rgba.withUnsafeMutableBytes { raw -> Bool in
      guard let ctx = CGContext(
        data: raw.baseAddress, width: ts, height: ts, bitsPerComponent: 16,
        bytesPerRow: ts * 8, space: cs,
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue
      ) else { return false }
      if mirror {
        ctx.translateBy(x: CGFloat(tw), y: 0)
        ctx.scaleBy(x: -1, y: 1)
      }
      ctx.draw(tileImg, in: CGRect(x: 0, y: ts - th, width: tw, height: th))
      return true
    }
    guard ok else { return false }

    if tw < ts {
      for y in 0..<th {
        let src = (y * ts + (tw - 1)) * 4
        let r = rgba[src], g = rgba[src + 1], b = rgba[src + 2]
        for x in tw..<ts {
          let dst = (y * ts + x) * 4
          rgba[dst] = r; rgba[dst + 1] = g; rgba[dst + 2] = b
        }
      }
    }
    if th < ts {
      let lastRow = (th - 1) * ts * 4
      let count = ts * 4
      for y in th..<ts {
        let dstRow = y * ts * 4
        for i in 0..<count { rgba[dstRow + i] = rgba[lastRow + i] }
      }
    }

    CVPixelBufferLockBaseAddress(pixelBuffer, [])
    defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
    guard let yPtr = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0)?
            .assumingMemoryBound(to: UInt16.self),
          let uvPtr = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1)?
            .assumingMemoryBound(to: UInt16.self) else { return false }
    let yStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0) / 2
    let uvStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1) / 2

    // 10-bit BT.709 limited range using 16-bit input shifted >> 6 to [0..1023]:
    // Y  = 64  + (186*R + 627*G + 63*B + 512) >> 10
    // Cb = 512 + (-103*R - 345*G + 448*B + 512) >> 10
    // Cr = 512 + (448*R - 407*G - 41*B + 512) >> 10
    rgba.withUnsafeBufferPointer { buf in
      let p = buf.baseAddress!
      for y in 0..<ts {
        let rOff = y * ts * 4
        let yRow = y * yStride
        for x in 0..<ts {
          let i = rOff + x * 4
          let r = Int(p[i] >> 6)
          let g = Int(p[i + 1] >> 6)
          let b = Int(p[i + 2] >> 6)
          let yv = 64 + ((186 * r + 627 * g + 63 * b + 512) >> 10)
          yPtr[yRow + x] = UInt16(max(0, min(1023, yv))) << 6
        }
      }
      for y in stride(from: 0, to: ts, by: 2) {
        let uvRow = (y >> 1) * uvStride
        let r0 = y * ts * 4
        let r1 = (y + 1) * ts * 4
        for x in stride(from: 0, to: ts, by: 2) {
          let i00 = r0 + x * 4, i01 = i00 + 4
          let i10 = r1 + x * 4, i11 = i10 + 4
          let r = (Int(p[i00] >> 6) + Int(p[i01] >> 6) + Int(p[i10] >> 6) + Int(p[i11] >> 6) + 2) >> 2
          let g = (Int(p[i00+1] >> 6) + Int(p[i01+1] >> 6) + Int(p[i10+1] >> 6) + Int(p[i11+1] >> 6) + 2) >> 2
          let b = (Int(p[i00+2] >> 6) + Int(p[i01+2] >> 6) + Int(p[i10+2] >> 6) + Int(p[i11+2] >> 6) + 2) >> 2
          let cb = 512 + ((-103 * r - 345 * g + 448 * b + 512) >> 10)
          let cr = 512 + ((448 * r - 407 * g - 41 * b + 512) >> 10)
          uvPtr[uvRow + x] = UInt16(max(0, min(1023, cb))) << 6
          uvPtr[uvRow + x + 1] = UInt16(max(0, min(1023, cr))) << 6
        }
      }
    }
    return true
  }

  /// Fast fixed-point BT.709 limited-range RGBA8 → NV12 conversion (for giant 8-bit tiled crops).
  private static func fillNV12(
    _ tileImg: CGImage, tw: Int, th: Int, mirror: Bool, cs: CGColorSpace,
    scratch rgba: inout [UInt8], pixelBuffer: CVPixelBuffer
  ) -> Bool {
    let ts = tileSize
    let ok = rgba.withUnsafeMutableBytes { raw -> Bool in
      guard let ctx = CGContext(
        data: raw.baseAddress, width: ts, height: ts, bitsPerComponent: 8,
        bytesPerRow: ts * 4, space: cs,
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
      ) else { return false }
      if mirror {
        ctx.translateBy(x: CGFloat(tw), y: 0)
        ctx.scaleBy(x: -1, y: 1)
      }
      ctx.draw(tileImg, in: CGRect(x: 0, y: ts - th, width: tw, height: th))
      return true
    }
    guard ok else { return false }

    if tw < ts {
      for y in 0..<th {
        let src = (y * ts + (tw - 1)) * 4
        let r = rgba[src], g = rgba[src + 1], b = rgba[src + 2]
        for x in tw..<ts {
          let dst = (y * ts + x) * 4
          rgba[dst] = r; rgba[dst + 1] = g; rgba[dst + 2] = b
        }
      }
    }
    if th < ts {
      let lastRow = (th - 1) * ts * 4
      let count = ts * 4
      for y in th..<ts {
        let dstRow = y * ts * 4
        for i in 0..<count { rgba[dstRow + i] = rgba[lastRow + i] }
      }
    }

    CVPixelBufferLockBaseAddress(pixelBuffer, [])
    defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
    guard let yPtr = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0)?
            .assumingMemoryBound(to: UInt8.self),
          let uvPtr = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1)?
            .assumingMemoryBound(to: UInt8.self) else { return false }
    let yStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
    let uvStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1)

    rgba.withUnsafeBufferPointer { buf in
      let p = buf.baseAddress!
      for y in 0..<ts {
        let rOff = y * ts * 4
        let yRow = y * yStride
        for x in 0..<ts {
          let i = rOff + x * 4
          let r = Int(p[i]), g = Int(p[i + 1]), b = Int(p[i + 2])
          let yv = 16 + ((47 * r + 157 * g + 16 * b + 128) >> 8)
          yPtr[yRow + x] = UInt8(max(0, min(255, yv)))
        }
      }
      for y in stride(from: 0, to: ts, by: 2) {
        let uvRow = (y >> 1) * uvStride
        let r0 = y * ts * 4
        let r1 = (y + 1) * ts * 4
        for x in stride(from: 0, to: ts, by: 2) {
          let i00 = r0 + x * 4, i01 = i00 + 4
          let i10 = r1 + x * 4, i11 = i10 + 4
          let r = (Int(p[i00]) + Int(p[i01]) + Int(p[i10]) + Int(p[i11]) + 2) >> 2
          let g = (Int(p[i00+1]) + Int(p[i01+1]) + Int(p[i10+1]) + Int(p[i11+1]) + 2) >> 2
          let b = (Int(p[i00+2]) + Int(p[i01+2]) + Int(p[i10+2]) + Int(p[i11+2]) + 2) >> 2
          let cb = 128 + ((-26 * r - 86 * g + 112 * b + 128) >> 8)
          let cr = 128 + ((112 * r - 102 * g - 10 * b + 128) >> 8)
          uvPtr[uvRow + x] = UInt8(max(0, min(255, cb)))
          uvPtr[uvRow + x + 1] = UInt8(max(0, min(255, cr)))
        }
      }
    }
    return true
  }

  private static func assembleGridHeic(
    tiles: [Data], hvcc: Data, width: Int, height: Int,
    rows: Int, cols: Int, bitDepth: UInt8, icc: Data?, irotAngle: UInt8
  ) -> Data {
    let n = tiles.count
    let gridId = UInt16(n + 1)

    var ftypBody = Data()
    ftypBody.append(contentsOf: "heic".utf8)
    appendBE32(&ftypBody, 0)
    ftypBody.append(contentsOf: "mif1".utf8)
    ftypBody.append(contentsOf: "heic".utf8)
    let ftyp = box("ftyp", ftypBody)

    var hdlrBody = Data(repeating: 0, count: 4)
    hdlrBody.append(contentsOf: "pict".utf8)
    hdlrBody.append(Data(repeating: 0, count: 13))
    let hdlr = fullBox("hdlr", hdlrBody)

    var pitmBody = Data()
    appendBE16(&pitmBody, gridId)
    let pitm = fullBox("pitm", pitmBody)

    var iinfBody = Data()
    appendBE16(&iinfBody, UInt16(n + 1))
    for i in 1...n {
      var infe = Data()
      appendBE16(&infe, UInt16(i))
      appendBE16(&infe, 0)
      infe.append(contentsOf: "hvc1".utf8)
      infe.append(0)
      iinfBody.append(fullBox("infe", version: 2, flags: 1, infe))
    }
    do {
      var infe = Data()
      appendBE16(&infe, gridId)
      appendBE16(&infe, 0)
      infe.append(contentsOf: "grid".utf8)
      infe.append(0)
      iinfBody.append(fullBox("infe", version: 2, flags: 0, infe))
    }
    let iinf = fullBox("iinf", iinfBody)

    var dimgBody = Data()
    appendBE16(&dimgBody, gridId)
    appendBE16(&dimgBody, UInt16(n))
    for i in 1...n { appendBE16(&dimgBody, UInt16(i)) }
    let iref = fullBox("iref", box("dimg", dimgBody))

    // Properties: 1=hvcC, 2=tile ispe, 3=pixi, 4=grid ispe, 5=colr, [6=irot]
    var ipcoBody = Data()
    ipcoBody.append(box("hvcC", hvcc))
    var ispeTile = Data()
    appendBE32(&ispeTile, UInt32(tileSize))
    appendBE32(&ispeTile, UInt32(tileSize))
    ipcoBody.append(fullBox("ispe", ispeTile))
    ipcoBody.append(fullBox("pixi", Data([3, bitDepth, bitDepth, bitDepth])))
    var ispeGrid = Data()
    appendBE32(&ispeGrid, UInt32(width))
    appendBE32(&ispeGrid, UInt32(height))
    ipcoBody.append(fullBox("ispe", ispeGrid))
    if let icc = icc {
      var colr = Data("prof".utf8)
      colr.append(icc)
      ipcoBody.append(box("colr", colr))
    } else {
      var colr = Data("nclx".utf8)
      appendBE16(&colr, 1); appendBE16(&colr, 1); appendBE16(&colr, 1); colr.append(0)
      ipcoBody.append(box("colr", colr))
    }
    let hasIrot = irotAngle != 0
    if hasIrot {
      ipcoBody.append(box("irot", Data([irotAngle & 0x03])))
    }
    let ipco = box("ipco", ipcoBody)

    var ipmaBody = Data()
    appendBE32(&ipmaBody, UInt32(n + 1))
    for i in 1...n {
      appendBE16(&ipmaBody, UInt16(i))
      ipmaBody.append(contentsOf: [4, 0x81, 2, 3, 5])
    }
    appendBE16(&ipmaBody, gridId)
    if hasIrot {
      ipmaBody.append(contentsOf: [4, 4, 3, 5, 0x86]) // essential irot(6)
    } else {
      ipmaBody.append(contentsOf: [3, 4, 3, 5])
    }
    let ipma = fullBox("ipma", ipmaBody)
    let iprp = box("iprp", ipco + ipma)

    var idatBody = Data([0, 0, UInt8(rows - 1), UInt8(cols - 1)])
    appendBE16(&idatBody, UInt16(width))
    appendBE16(&idatBody, UInt16(height))
    let idat = box("idat", idatBody)

    func buildIloc(mdatDataStart: UInt32) -> Data {
      var b = Data([0x44, 0x00])
      appendBE16(&b, UInt16(n + 1))
      var cursor = mdatDataStart
      for i in 0..<n {
        appendBE16(&b, UInt16(i + 1))
        appendBE16(&b, 0)
        appendBE16(&b, 0)
        appendBE16(&b, 1)
        appendBE32(&b, cursor)
        appendBE32(&b, UInt32(tiles[i].count))
        cursor += UInt32(tiles[i].count)
      }
      appendBE16(&b, gridId)
      appendBE16(&b, 1)
      appendBE16(&b, 0)
      appendBE16(&b, 1)
      appendBE32(&b, 0)
      appendBE32(&b, UInt32(idatBody.count))
      return fullBox("iloc", version: 1, b)
    }

    let dummyMeta = fullBox("meta", hdlr + pitm + iinf + iref + iprp + idat + buildIloc(mdatDataStart: 0))
    let mdatDataStart = UInt32(ftyp.count + dummyMeta.count + 8)
    let meta = fullBox("meta", hdlr + pitm + iinf + iref + iprp + idat + buildIloc(mdatDataStart: mdatDataStart))
    var totalTileBytes = 0
    for t in tiles { totalTileBytes += t.count }
    var mdat = Data(capacity: 8 + totalTileBytes)
    appendBE32(&mdat, UInt32(8 + totalTileBytes))
    mdat.append(contentsOf: "mdat".utf8)
    for t in tiles { mdat.append(t) }
    var out = Data(capacity: ftyp.count + meta.count + mdat.count)
    out.append(ftyp)
    out.append(meta)
    out.append(mdat)
    return out
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// RegionCropperNative — bounded-memory crop + rotate + flip on iOS (RUN-01 /
// RV-02). Maps post-transform crop coordinates back to stored pixels, crops
// lazily via CGImage.cropping(to:) so only the requested region is decoded,
// and uses HeicTilesNative for large opaque HEIC outputs so 200 MP crops and
// rotations stay within ~120–180 MB RAM instead of decoding 4 GB of RGBA.
// ─────────────────────────────────────────────────────────────────────────────
private enum RegionCropperNative {
  static func crop(
    _ data: Data,
    rotationQuarters: Int, flipH: Bool, flipV: Bool,
    fl: Double, ft: Double, fw: Double, fh: Double,
    format: String, quality: Int, targetDepth: Int, toSdr: Bool, knownAlpha: Bool = false
  ) -> Data? {
    let lazyOpts: [CFString: Any] = [
      kCGImageSourceShouldCache: false,
      kCGImageSourceShouldCacheImmediately: false,
    ]
    guard let source = CGImageSourceCreateWithData(data as CFData, lazyOpts as CFDictionary),
          CGImageSourceGetCount(source) > 0,
          let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let storedW = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
          let storedH = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
          storedW > 0 && storedH > 0 else {
      return nil
    }
    let srcOri = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
    let combinedOri = OrientationMath.compose(
      src: srcOri, rotCw: rotationQuarters, flipH: flipH, flipV: flipV)
    let swapped = (5...8).contains(combinedOri)
    let dispW = swapped ? storedH : storedW
    let dispH = swapped ? storedW : storedH

    let cl = max(0, min(Int((fl * Double(dispW)).rounded()), dispW - 1))
    let ct = max(0, min(Int((ft * Double(dispH)).rounded()), dispH - 1))
    let cw = max(1, min(Int((fw * Double(dispW)).rounded()), dispW - cl))
    let ch = max(1, min(Int((fh * Double(dispH)).rounded()), dispH - ct))
    let (sl, st, sr, sb) = OrientationMath.storedRect(
      orientation: combinedOri, storedW: storedW, storedH: storedH,
      l: cl, t: ct, r: cl + cw, b: ct + ch)
    let cropRect = CGRect(x: sl, y: st, width: sr - sl, height: sb - st)
    let outPixels = cw * ch

    let fmt = format.lowercased()
    let hasAlphaProp = ((props[kCGImagePropertyHasAlpha] as? NSNumber)?.boolValue ?? false) || knownAlpha

    // Giant opaque HEIC (or any opaque 10-bit HEIC crop): tile-encode directly
    // from stored pixels with VideoToolbox + irot/mirror — bounded memory even
    // for a full-frame 200 MP 90° rotation!
    if fmt == "heic" && !hasAlphaProp && !toSdr && (outPixels > 16_000_000 || targetDepth == 10)
      && ImageEncoderNative.decodesByRegion(source) {
      let srcDepth = (props[kCGImagePropertyDepth] as? NSNumber)?.intValue ?? 8
      let tenBit = targetDepth == 10 || (targetDepth == 0 && srcDepth > 8)
      if let tiled = HeicTilesNative.encode(
        data: data, source: source, srcProps: props, cropRect: cropRect,
        orientation: combinedOri, quality: quality, tenBit: tenBit
      ) {
        NSLog("hayn/crop: tiled-heic \(cw)x\(ch) depth:\(tenBit ? 10 : 8) ori:\(combinedOri) → \(tiled.count)")
        return tiled
      }
      // The full decode below was not admitted for this size (RUN-07).
      if outPixels > 50_000_000 {
        NSLog("hayn/crop: tiled-heic failed at \(cw)x\(ch); no full-frame fallback")
        return nil
      }
      NSLog("hayn/crop: tiled-heic failed; full decode")
    }

    guard let base = SdrDecode.primary(source, toSdr: toSdr),
          let cropped = base.cropping(to: cropRect) else {
      return nil
    }

    // For HEIC only, if the cropped region itself is huge (> 64 MP) and opaque
    // (fallback if HeicTilesNative didn't run), avoid allocating a second full
    // rotated RGBA buffer by encoding with the composed orientation tag. Never
    // tag JPEG here because DarkLib's canonical metadata transplant normalises
    // EXIF Orientation to 1.
    let a = cropped.alphaInfo
    let hasAlpha = !(a == .none || a == .noneSkipFirst || a == .noneSkipLast)
    let useTagOrientation = fmt == "heic" && outPixels > 64_000_000 && !hasAlpha
    var finalImg: CGImage
    if useTagOrientation {
      finalImg = cropped
    } else if combinedOri == 1 {
      finalImg = cropped
    } else {
      guard let baked = ImageBaker.bake(cropped, exifOrientation: combinedOri) else {
        return nil
      }
      finalImg = baked
    }

    if targetDepth == 8 && finalImg.bitsPerComponent > 8 {
      guard let flat = ImageEncoderNative.redraw8Bit(finalImg) else { return nil }
      finalImg = flat
    } else if targetDepth == 10 && fmt == "heic" && finalImg.bitsPerComponent <= 8 {
      guard let deep = ImageEncoderNative.redraw16Bit(finalImg) else { return nil }
      finalImg = deep
    }

    let uti: CFString
    switch fmt {
    case "heic": uti = "public.heic" as CFString
    case "jpeg", "jpg": uti = "public.jpeg" as CFString
    case "png": uti = "public.png" as CFString
    default: return nil
    }
    let out = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(out as CFMutableData, uti, 1, nil) else {
      return nil
    }
    var destProps: [CFString: Any] = [:]
    if fmt != "png" {
      destProps[kCGImageDestinationLossyCompressionQuality] =
        max(0.0, min(1.0, Double(quality) / 100.0))
    }
    if useTagOrientation && combinedOri != 1 {
      destProps[kCGImagePropertyOrientation] = combinedOri
    }
    CGImageDestinationAddImage(dest, finalImg, destProps as CFDictionary)
    guard CGImageDestinationFinalize(dest) else { return nil }
    let res = out as Data
    return res.isEmpty ? nil : res
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// InPlaceEditorNative — non-destructive in-place photo editing via PhotoKit's
// PHContentEditingOutput (docs/25-IN-PLACE-EDITING.md). Preserves asset ID,
// albums, favourites, creationDate, location and Photos' native Revert to
// Original. Supports JPEG on all iOS versions and HEIC (8/10-bit) on iOS 17+.
// Rejects Live Photos and unsupported formats (PNG/WebP/AVIF) cleanly.
// ─────────────────────────────────────────────────────────────────────────────
private enum InPlaceEditorNative {
  /// Whether [id] can be edited in place, checked before encoding so the
  /// caller saves a copy instead (EDIT-06/07): a Live Photo is refused
  /// (docs/25 §2.3: its paired video would no longer match), and HEIC output
  /// needs iOS 17 (`renderedContentURL(for:)`).
  static func support(id: String) -> [String: Any] {
    var heic = false
    if #available(iOS 17.0, *) { heic = true }
    guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject
    else { return ["ok": false, "reason": "not found", "heic": heic] }
    if asset.mediaSubtypes.contains(.photoLive) {
      return ["ok": false, "reason": "live photo", "heic": heic]
    }
    if !asset.canPerform(.content) {
      return ["ok": false, "reason": "not editable", "heic": heic]
    }
    return ["ok": true, "reason": "", "heic": heic]
  }

  /// Answers `{status, reason}` like Android (EDIT-01). Photos keeps the
  /// original (Revert to Original), so nothing is ever damaged here:
  /// ok, refused (not attempted or failed), or denied (the user declined).
  static func edit(
    id: String, bytes: Data, format: String, completion: @escaping ([String: String]) -> Void
  ) {
    func refuse(_ reason: String) {
      NSLog("hayn/inplace: %@", reason)
      completion(["status": "refused", "reason": reason])
    }
    let fmt = format.lowercased()
    let targetType: UTType
    switch fmt {
    case "jpeg", "jpg":
      targetType = .jpeg
    case "heic":
      if #available(iOS 17.0, *) {
        targetType = .heic
      } else {
        return refuse("HEIC in place needs iOS 17")
      }
    default:
      return refuse("unsupported format \(fmt)")
    }

    guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else {
      return refuse("asset not found")
    }
    if asset.mediaSubtypes.contains(.photoLive) {
      return refuse("live photo")
    }

    let opts = PHContentEditingInputRequestOptions()
    // An "Optimize iPhone Storage" original is fetched rather than failing
    // after the whole encode (EDIT-06).
    opts.isNetworkAccessAllowed = true
    opts.canHandleAdjustmentData = { _ in true }
    asset.requestContentEditingInput(with: opts) { input, _ in
      guard let input = input else {
        return refuse("no content editing input")
      }
      DispatchQueue.global(qos: .userInitiated).async {
        let output = PHContentEditingOutput(contentEditingInput: input)
        let adjPayload = "{\"op\":\"crop\",\"fmt\":\"\(fmt)\",\"ts\":\(Int(Date().timeIntervalSince1970))}"
        output.adjustmentData = PHAdjustmentData(
          formatIdentifier: "app.naqaa.hayn.crop",
          formatVersion: "1.0",
          data: Data(adjPayload.utf8)
        )
        do {
          let destUrl: URL
          if #available(iOS 17.0, *) {
            destUrl = try output.renderedContentURL(for: targetType)
          } else {
            destUrl = output.renderedContentURL
          }
          try bytes.write(to: destUrl, options: .atomic)
        } catch {
          return refuse("write failed: \(error.localizedDescription)")
        }
        PHPhotoLibrary.shared().performChanges({
          let req = PHAssetChangeRequest(for: asset)
          req.contentEditingOutput = output
        }) { ok, err in
          if ok {
            completion(["status": "ok"])
          } else if let err = err as NSError?, err.domain == PHPhotosErrorDomain,
                    err.code == PHPhotosError.userCancelled.rawValue {
            completion(["status": "denied"])
          } else {
            refuse("performChanges failed: \(err?.localizedDescription ?? "unknown")")
          }
        }
      }
    }
  }

  /// Test only: saves [photo] with [video] as its paired video and answers
  /// `{id, live}`, live being whether Photos made it a Live Photo.
  static func debugSaveLivePhoto(
    photo: String, video: String, completion: @escaping ([String: Any]?) -> Void
  ) {
    var placeholder: PHObjectPlaceholder?
    PHPhotoLibrary.shared().performChanges({
      let req = PHAssetCreationRequest.forAsset()
      req.addResource(with: .photo, fileURL: URL(fileURLWithPath: photo), options: nil)
      req.addResource(with: .pairedVideo, fileURL: URL(fileURLWithPath: video), options: nil)
      placeholder = req.placeholderForCreatedAsset
    }) { ok, err in
      guard ok, let id = placeholder?.localIdentifier else {
        NSLog("hayn/test: live photo not saved: %@", err?.localizedDescription ?? "unknown")
        return completion(nil)
      }
      completion(["id": id, "live": debugAssetState(id: id)?["live"] ?? false])
    }
  }

  /// Test only: a new album holding [ids] in that order; answers its id.
  static func debugMakeAlbum(title: String, ids: [String], completion: @escaping (String?) -> Void) {
    let assets = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
    var ordered: [PHAsset] = []
    for id in ids {
      assets.enumerateObjects { a, _, stop in
        if a.localIdentifier == id { ordered.append(a); stop.pointee = true }
      }
    }
    var placeholder: PHObjectPlaceholder?
    PHPhotoLibrary.shared().performChanges({
      let req = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: title)
      req.addAssets(ordered as NSArray)
      placeholder = req.placeholderForCreatedAssetCollection
    }) { ok, _ in completion(ok ? placeholder?.localIdentifier : nil) }
  }

  /// The photo at full size as Photos shows it, from iCloud when needed: the
  /// asset's resource can be the small copy "Optimize iPhone Storage" leaves
  /// (AUD-11). (nil, reason) when it cannot be had.
  static func readFullBytes(id: String, completion: @escaping (Data?, String?) -> Void) {
    guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else {
      completion(nil, "asset not found")
      return
    }
    let opts = PHImageRequestOptions()
    opts.deliveryMode = .highQualityFormat
    opts.isNetworkAccessAllowed = true
    opts.version = .current
    PHImageManager.default().requestImageDataAndOrientation(for: asset, options: opts) {
      data, _, _, info in
      if let data, !data.isEmpty, info?[PHImageResultIsDegradedKey] as? Bool != true {
        completion(data, nil)
      } else {
        let error = info?[PHImageErrorKey] as? Error
        completion(nil, error?.localizedDescription ?? "no full-size data")
      }
    }
  }

  /// Test only: what Photos holds for [id] (`{live, edited, resources}`).
  static func debugAssetState(id: String) -> [String: Any]? {
    guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject
    else { return nil }
    let resources = PHAssetResource.assetResources(for: asset)
    return [
      "favorite": asset.isFavorite,
      "created": Int((asset.creationDate?.timeIntervalSince1970 ?? 0) * 1000),
      "live": asset.mediaSubtypes.contains(.photoLive),
      "edited": resources.contains { $0.type == .fullSizePhoto },
      "resources": resources.map { "\($0.type.rawValue)" },
    ]
  }

  /// The current edited rendition (`.fullSizePhoto`) when the asset has
  /// non-destructive adjustments, so every reader sees what Photos shows
  /// (EDIT-08). (nil, nil) when it has none; (nil, reason) when it has one
  /// that cannot be read, which the caller must not answer with the unedited
  /// original (EDIT-09).
  static func readCurrentBytes(id: String, completion: @escaping (Data?, String?) -> Void) {
    guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else {
      completion(nil, "asset not found")
      return
    }
    let resources = PHAssetResource.assetResources(for: asset)
    guard let edited = resources.first(where: { $0.type == .fullSizePhoto }) else {
      completion(nil, nil)
      return
    }
    let opts = PHAssetResourceRequestOptions()
    opts.isNetworkAccessAllowed = true
    let buf = NSMutableData()
    PHAssetResourceManager.default().requestData(
      for: edited,
      options: opts,
      dataReceivedHandler: { chunk in buf.append(chunk) },
      completionHandler: { err in
        if let err = err {
          completion(nil, "edited rendition unreadable: \(err.localizedDescription)")
          return
        }
        let data = buf as Data
        completion(data.isEmpty ? nil : data, data.isEmpty ? "edited rendition empty" : nil)
      }
    )
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// OriginalReplacerNative — "replace original" in the compress screen
// (Hayn EDIT-15, docs/16 §1, docs/25 §6). Photos keeps the original next to a
// PHContentEditingOutput edit, which saves no space, so the smaller encode is
// saved as a new asset that stands in for the original: capture date,
// favourite, hidden state and its index in every album it is in (location
// when asked). The original is deleted later, with the rest of the batch, in
// one change (one prompt; Recently Deleted keeps it 30 days). Recently Saved
// order cannot be kept: Photos sets addedDate on every new asset.
// ─────────────────────────────────────────────────────────────────────────────
private enum OriginalReplacerNative {
  /// Answers `{status, newId?, reason}`: ok (the copy stands in), denied (the
  /// user declined), refused (not done; newId set when a copy was created
  /// but could not take the original's place, so the caller removes it).
  static func replaceWithCopy(
    id: String, bytes: Data, filename: String, keepLocation: Bool,
    completion: @escaping ([String: Any]) -> Void
  ) {
    func refuse(_ reason: String, newId: String? = nil) {
      NSLog("hayn/replace: %@", reason)
      var answer: [String: Any] = ["status": "refused", "reason": reason]
      if let newId { answer["newId"] = newId }
      completion(answer)
    }
    guard let original = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject
    else { return refuse("asset not found") }
    if original.mediaSubtypes.contains(.photoLive) { return refuse("live photo") }
    guard original.canPerform(.delete) else { return refuse("original cannot be deleted") }

    // Where the original sits, read before anything changes.
    var places: [(PHAssetCollection, Int)] = []
    let albums = PHAssetCollection.fetchAssetCollectionsContaining(original, with: .album, options: nil)
    albums.enumerateObjects { album, _, _ in
      guard album.canPerform(.addContent), album.canPerform(.removeContent) else { return }
      let index = PHAsset.fetchAssets(in: album, options: nil).index(of: original)
      if index != NSNotFound { places.append((album, index)) }
    }

    // A moving AVIF is refused as data (3302) and taken from a file (ANIM-02).
    var sequence: URL?
    if bytes.count >= 12, bytes.subdata(in: 4..<12) == Data("ftypavis".utf8) {
      let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("hayn-bake-\(UUID().uuidString).avif")
      do { try bytes.write(to: url) } catch { return refuse("sequence not written") }
      sequence = url
    }
    var placeholder: PHObjectPlaceholder?
    PHPhotoLibrary.shared().performChanges({
      let req = PHAssetCreationRequest.forAsset()
      let opts = PHAssetResourceCreationOptions()
      opts.originalFilename = filename
      if let sequence {
        req.addResource(with: .photo, fileURL: sequence, options: opts)
      } else {
        req.addResource(with: .photo, data: bytes, options: opts)
      }
      req.creationDate = original.creationDate
      if keepLocation { req.location = original.location }
      req.isFavorite = original.isFavorite
      req.isHidden = original.isHidden
      placeholder = req.placeholderForCreatedAsset
    }) { ok, err in
      if let sequence { try? FileManager.default.removeItem(at: sequence) }
      if let err = err as NSError?, err.domain == PHPhotosErrorDomain,
         err.code == PHPhotosError.userCancelled.rawValue {
        return completion(["status": "denied"])
      }
      guard ok, let newId = placeholder?.localIdentifier else {
        return refuse("copy not saved: \(err?.localizedDescription ?? "unknown")")
      }
      // The copy must be a readable photo before it stands in for anything.
      guard let copy = PHAsset.fetchAssets(withLocalIdentifiers: [newId], options: nil).firstObject,
            copy.pixelWidth > 0, copy.pixelHeight > 0,
            PHAssetResource.assetResources(for: copy).contains(where: { $0.type == .photo })
      else { return refuse("copy unreadable", newId: newId) }
      if places.isEmpty { return completion(["status": "ok", "newId": newId]) }

      // Insert before removing in one change per album: the index holds
      // (docs/25 §6: (0,1,2) → (0,1,2)). A placeholder here would fail.
      PHPhotoLibrary.shared().performChanges({
        for (album, index) in places {
          let assets = PHAsset.fetchAssets(in: album, options: nil)
          guard let req = PHAssetCollectionChangeRequest(for: album, assets: assets) else { continue }
          req.insertAssets([copy] as NSArray, at: IndexSet(integer: min(index, assets.count)))
          req.removeAssets([original] as NSArray)
        }
      }) { ok, err in
        if ok {
          completion(["status": "ok", "newId": newId])
        } else {
          refuse("albums not updated: \(err?.localizedDescription ?? "unknown")", newId: newId)
        }
      }
    }
  }

  /// Deletes [ids] in one change: "ok", "denied" (the user kept them) or
  /// "refused".
  static func delete(ids: [String], completion: @escaping (String) -> Void) {
    let assets = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
    if assets.count == 0 { return completion("ok") }
    PHPhotoLibrary.shared().performChanges({
      PHAssetChangeRequest.deleteAssets(assets)
    }) { ok, err in
      if ok { return completion("ok") }
      if let err = err as NSError?, err.domain == PHPhotosErrorDomain,
         err.code == PHPhotosError.userCancelled.rawValue {
        return completion("denied")
      }
      // A declined delete can also come as Cocoa error 3072 (cancelled).
      if let err = err as NSError?, err.domain == NSCocoaErrorDomain, err.code == 3072 {
        return completion("denied")
      }
      NSLog("hayn/replace: delete failed: %@", err?.localizedDescription ?? "unknown")
      completion("refused")
    }
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// VideoResearchNative — test only (docs/27-VIDEO-RESEARCH.md). AVFoundation's
// view of the frame-numbered research videos: duration, natural size, and at
// each time (zero tolerance) the frame number and the halves' boundary; and
// the VideoToolbox encoders with their hardware flag.
// Frame number: left half (n % 16) * 12 + 22, right half (n / 16) * 12 + 22.
// ─────────────────────────────────────────────────────────────────────────────
private enum VideoResearchNative {
  @available(iOS 16.0, *)
  static func probe(path: String, timesUs: [Int64], completion: @escaping ([String: Any]) -> Void) {
    let asset = AVURLAsset(url: URL(fileURLWithPath: path))
    Task {
      var out: [String: Any] = [:]
      do {
        let duration = try await asset.load(.duration)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
          return completion(["error": "no video track"])
        }
        let size = try await track.load(.naturalSize)
        out["durationMs"] = Int((duration.seconds * 1000).rounded())
        out["naturalSize"] = "\(Int(size.width))x\(Int(size.height))"
        let gen = AVAssetImageGenerator(asset: asset)
        gen.requestedTimeToleranceBefore = .zero
        gen.requestedTimeToleranceAfter = .zero
        var frames: [String] = []
        for t in timesUs {
          let (img, actual) = try await gen.image(at: CMTime(value: t, timescale: 1_000_000))
          frames.append("n=\(index(img)) \(img.width)x\(img.height) split=\(split(img)) @\(Int((actual.seconds * 1000).rounded()))ms")
        }
        out["frames"] = frames
      } catch {
        out["error"] = error.localizedDescription
      }
      completion(out)
    }
  }

  private static func channelSkip(_ img: CGImage) -> Int {
    switch img.alphaInfo {
    case .first, .premultipliedFirst, .noneSkipFirst: return 1
    default: return 0
    }
  }

  private static func value(_ img: CGImage, _ data: Data, _ x: Int) -> Int {
    Int(data[(img.height / 2) * img.bytesPerRow + x * (img.bitsPerPixel / 8) + channelSkip(img)])
  }

  private static func index(_ img: CGImage) -> Int {
    let data = img.dataProvider!.data! as Data
    func step(_ x: Int) -> Int {
      let tv = Double(value(img, data, x)) * 219 / 255 + 16
      return Int(((tv - 22) / 12).rounded())
    }
    return step(img.width / 4) + 16 * step(3 * img.width / 4)
  }

  private static func split(_ img: CGImage) -> Int {
    let data = img.dataProvider!.data! as Data
    for x in 1..<img.width where abs(value(img, data, x) - value(img, data, x - 1)) > 20 {
      return x
    }
    return -1
  }

  static func encoders() -> [String] {
    var list: CFArray?
    VTCopyVideoEncoderList(nil, &list)
    return ((list as? [Any]) ?? []).compactMap { item in
      guard let e = item as? [String: Any] else { return nil }
      let name = e[kVTVideoEncoderList_EncoderName as String] as? String ?? "?"
      let codec = (e[kVTVideoEncoderList_CodecType as String] as? NSNumber)?.uint32Value ?? 0
      let fourcc = String(bytes: withUnsafeBytes(of: codec.bigEndian) { Array($0) }, encoding: .ascii) ?? "?"
      let hw = e[kVTVideoEncoderList_IsHardwareAccelerated as String] as? Bool ?? false
      var line = "\(fourcc) hw=\(hw) \(name)"
      if hw, fourcc == "avc1" || fourcc == "hvc1" {
        if #available(iOS 17.4, *) {
          line += " " + controls(codec: codec)
        }
      }
      return line
    }
  }

  /// What a hardware H.264/HEVC encoder lets the caller control (quality
  /// target, bit rates, 10-bit profiles), at 1080p and 4K. Test only.
  @available(iOS 17.4, *)
  private static func controls(codec: UInt32) -> String {
    var parts: [String] = []
    for (w, h) in [(1920, 1080), (3840, 2160)] {
      var dict: CFDictionary?
      var id: CFString?
      let spec = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary
      let st = VTCopySupportedPropertyDictionaryForEncoder(
        width: Int32(w), height: Int32(h), codecType: codec,
        encoderSpecification: spec, encoderIDOut: &id, supportedPropertiesOut: &dict)
      guard st == noErr, let props = dict as? [String: Any] else {
        parts.append("\(w)x\(h)=unsupported(\(st))")
        continue
      }
      let keys: [(String, CFString)] = [
        ("quality", kVTCompressionPropertyKey_Quality),
        ("avgBitRate", kVTCompressionPropertyKey_AverageBitRate),
        ("cbr", kVTCompressionPropertyKey_ConstantBitRate),
        ("dataRateLimits", kVTCompressionPropertyKey_DataRateLimits),
        ("speedOverQuality", kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality),
        ("maxFrameDelay", kVTCompressionPropertyKey_MaxFrameDelayCount),
      ]
      let have = keys.filter { props[$0.1 as String] != nil }.map { $0.0 }
      var profiles = ""
      if let pl = props[kVTCompressionPropertyKey_ProfileLevel as String] as? [String: Any],
         let values = pl[kVTPropertySupportedValueListKey as String] as? [String] {
        profiles = " profiles=" + values.map { $0.replacingOccurrences(of: "_AutoLevel", with: "") }
          .joined(separator: ",")
      }
      parts.append("\(w)x\(h)=[\(have.joined(separator: ","))]\(profiles)")
    }
    return parts.joined(separator: " ")
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// PhotoKit keeps the original video and installs a separate, verified MOV.
private enum VideoLibraryEditing {
  @MainActor private static var saving = Set<String>()
  private static func asset(_ id: String) -> PHAsset? {
    guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject,
          asset.mediaType == .video else { return nil }
    return asset
  }

  private static func revision(_ asset: PHAsset) -> Int64 {
    Int64(((asset.modificationDate ?? asset.creationDate)?.timeIntervalSince1970 ?? 0) * 1000)
  }

  static func failure(_ code: String, error: NSError? = nil) -> FlutterError {
    // NSError descriptions can contain Photos paths or other private data.
    let reference = error.map { "\($0.domain):\($0.code)" }
    NSLog("hayn/video: %@ %@", code, reference ?? "")
    return FlutterError(code: code, message: nil, details: reference)
  }

  @MainActor private static func stageCurrentFile(
    _ asset: PHAsset, allowDownload: Bool, result: @escaping FlutterResult
  ) {
    let expected = revision(asset)
    let options = PHVideoRequestOptions()
    options.version = .current
    options.deliveryMode = .highQualityFormat
    options.isNetworkAccessAllowed = allowDownload
    var resolved = false
    var activity = ProcessInfo.processInfo.systemUptime
    options.progressHandler = { _, _, _, _ in
      DispatchQueue.main.async { activity = ProcessInfo.processInfo.systemUptime }
    }
    let request = PHImageManager.default().requestAVAsset(forVideo: asset, options: options) { value, _, info in
      let error = info?[PHImageErrorKey] as? NSError
      let cloud = info?[PHImageResultIsInCloudKey] as? Bool ?? false
      let cancelled = info?[PHImageCancelledKey] as? Bool ?? false
      DispatchQueue.main.async {
        guard !resolved else { return }
        resolved = true
        if !allowDownload && (cloud || error?.domain == PHPhotosErrorDomain &&
            error?.code == PHPhotosError.networkAccessRequired.rawValue) {
          result(failure("video-download-required", error: error))
          return
        }
        if let error {
          let restricted = error.domain == PHPhotosErrorDomain &&
            (error.code == PHPhotosError.accessRestricted.rawValue ||
             error.code == PHPhotosError.accessUserDenied.rawValue)
          var networkError = error.domain == NSURLErrorDomain || cloud
          if #available(iOS 16.0, *), error.domain == PHPhotosErrorDomain,
             error.code == PHPhotosError.networkError.rawValue {
            networkError = true
          }
          let code = restricted ? "video-access-denied" :
            (allowDownload && networkError ? "video-download-failed" : "video-photos-failed")
          result(failure(code, error: error))
          return
        }
        guard !cancelled, let value else {
          result(failure("video-photos-failed"))
          return
        }
        guard let fileAsset = value as? AVURLAsset, fileAsset.url.isFileURL else {
          result(failure("video-composition"))
          return
        }
        // Keep the source asset alive until the filesystem copy is complete.
        // Rust and Flutter only receive the file from our own sandbox.
        DispatchQueue.global(qos: .userInitiated).async {
          let source = fileAsset.url
          let scoped = source.startAccessingSecurityScopedResource()
          defer { if scoped { source.stopAccessingSecurityScopedResource() } }
          let fm = FileManager.default
          let directory = fm.temporaryDirectory.appendingPathComponent(
            "hayn-video-source-\(UUID().uuidString)", isDirectory: true
          )
          let ext = source.pathExtension
          let destination = directory.appendingPathComponent(ext.isEmpty ? "source" : "source.\(ext)")
          do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            try fm.copyItem(at: source, to: destination)
            guard let latest = Self.asset(asset.localIdentifier), revision(latest) == expected else {
              try? fm.removeItem(at: directory)
              DispatchQueue.main.async { result(failure("video-changed")) }
              return
            }
            DispatchQueue.main.async { result(destination.path) }
          } catch {
            try? fm.removeItem(at: directory)
            DispatchQueue.main.async { result(failure("video-copy-failed", error: error as NSError)) }
          }
        }
      }
    }
    func checkTimeout() {
      guard !resolved else { return }
      let remaining = (allowDownload ? 45.0 : 20.0) -
        (ProcessInfo.processInfo.systemUptime - activity)
      if remaining > 0 {
        DispatchQueue.main.asyncAfter(deadline: .now() + remaining) { checkTimeout() }
        return
      }
      resolved = true
      PHImageManager.default().cancelImageRequest(request)
      result(failure(allowDownload ? "video-download-timeout" : "current-video-timeout"))
    }
    checkTimeout()
  }

  static func handle(_ method: String, args: [String: Any]?, result: @escaping FlutterResult) {
    guard let id = args?["id"] as? String, let asset = asset(id) else {
      let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
      let restricted = status == .denied || status == .restricted || status == .limited
      result(failure(restricted ? "video-access-denied" : "video-unavailable"))
      return
    }
    if method == "canSaveEdit" {
      result(asset.canPerform(.content))
      return
    }
    if method == "revision" {
      result(revision(asset))
      return
    }
    let expected = (args?["revision"] as? NSNumber)?.int64Value
    guard expected == nil || expected == revision(asset) else {
      result(FlutterError(code: "video-changed", message: nil, details: nil))
      return
    }
    if method == "currentFile" {
      Task { @MainActor in
        stageCurrentFile(asset, allowDownload: args?["allowDownload"] as? Bool ?? false, result: result)
      }
      return
    }
    guard let expected, let path = args?["path"] as? String,
          let adjustment = args?["adjustment"] as? [String: Any],
          let recipe = try? JSONSerialization.data(withJSONObject: adjustment),
          asset.canPerform(.content) else {
      result(FlutterError(code: "video-save-unsupported", message: nil, details: nil))
      return
    }
    Task { @MainActor in
      guard saving.insert(id).inserted else {
        result(FlutterError(code: "video-save-in-progress", message: nil, details: nil))
        return
      }
      defer { saving.remove(id) }
      do {
        let options = PHContentEditingInputRequestOptions()
        options.isNetworkAccessAllowed = false
        // We are editing the current version. Foreign recipes belong to
        // their editor, and claiming support would give us the wrong input.
        options.canHandleAdjustmentData = { _ in false }
        let input: PHContentEditingInput? = await withCheckedContinuation { continuation in
          asset.requestContentEditingInput(with: options) { input, _ in
            continuation.resume(returning: input)
          }
        }
        guard let input else {
          result(FlutterError(code: "video-changed-or-unavailable", message: nil, details: nil))
          return
        }
        let output = PHContentEditingOutput(contentEditingInput: input)
        output.adjustmentData = PHAdjustmentData(
          formatIdentifier: "app.naqaa.hayn.video-edit", formatVersion: "1", data: recipe
        )
        let destination = output.renderedContentURL
        try await Task.detached(priority: .userInitiated) {
          try FileManager.default.copyItem(at: URL(fileURLWithPath: path), to: destination)
        }.value
        guard let latest = Self.asset(id), revision(latest) == expected else {
          result(FlutterError(code: "video-changed", message: nil, details: nil))
          return
        }
        try await PHPhotoLibrary.shared().performChanges {
          PHAssetChangeRequest(for: latest).contentEditingOutput = output
        }
        result(nil)
      } catch {
        let error = error as NSError
        result(FlutterError(code: "video-save-failed", message: "\(error.domain):\(error.code)", details: nil))
      }
    }
  }
}

// VideoCompressorNative — re-encodes a video smaller with VideoToolbox (the
// iPhone's H.264/HEVC encoders are hardware), through AVAssetReader and
// AVAssetWriter (docs/27 §5). DarkVid plans the numbers; this runs them:
//   • H.265 or H.264 at the planned average bit rate;
//   • the planned size (shown orientation; the writer scales, and the track
//     keeps its rotation matrix);
//   • frames scheduled on the requested output grid when lowering the rate;
//   • HDR kept as HEVC Main10 with the source's colour, or turned into SDR
//     BT.709 by a video composition (H.264, image policy 2026-09-28);
//   • audio copied as it is, or re-encoded to AAC at a chosen bit rate.
// Progress and cancellation by job id; the result answers on completion.
// ─────────────────────────────────────────────────────────────────────────────
enum VideoCompressorNative {
  final class Job {
    private let lock = NSLock()
    private var value = 0.0
    private var stopped = false
    private var videoError: Error?

    var progress: Double {
      lock.lock(); defer { lock.unlock() }
      return value
    }

    var cancelled: Bool {
      lock.lock(); defer { lock.unlock() }
      return stopped
    }

    var videoFailure: Error? {
      lock.lock(); defer { lock.unlock() }
      return videoError
    }

    func failVideo(_ error: Error) {
      lock.lock(); defer { lock.unlock() }
      videoError = error
    }

    func update(_ progress: Double) {
      lock.lock(); defer { lock.unlock() }
      value = progress
    }

    func cancel() {
      lock.lock(); defer { lock.unlock() }
      stopped = true
    }
  }

  private static let lock = NSLock()
  private static var jobs: [String: Job] = [:]

  static func encoders() -> [String: Bool] {
    var list: CFArray?
    VTCopyVideoEncoderList(nil, &list)
    var hevc = false, avc = false
    for item in (list as? [[String: Any]]) ?? [] {
      guard item[kVTVideoEncoderList_IsHardwareAccelerated as String] as? Bool == true,
            let type = (item[kVTVideoEncoderList_CodecType as String] as? NSNumber)?.uint32Value
      else { continue }
      if type == kCMVideoCodecType_HEVC { hevc = true }
      if type == kCMVideoCodecType_H264 { avc = true }
    }
    // Every iPhone with a hardware HEVC encoder (A10 and later) encodes Main10
    // (measured on iPhone 13 Pro: docs/27 §5).
    return ["hevc": hevc, "avc": avc, "hevc10bit": hevc]
  }

  static func progress(_ id: String) -> Double {
    lock.lock(); defer { lock.unlock() }
    return jobs[id]?.progress ?? -1
  }

  static func cancel(_ id: String) {
    lock.lock(); let job = jobs[id]; lock.unlock()
    // Let the worker queues finish their writer inputs before ending the
    // session, so cancellation cannot strand the dispatch group.
    job?.cancel()
  }

  private static func finish(_ id: String) {
    lock.lock(); jobs[id] = nil; lock.unlock()
  }

  static func start(
    id: String, input: String, output: String, hevc: Bool, bitrate: Int,
    width: Int, height: Int, fps: Int, keepHdr: Bool, audioBitrate: Int,
    startUs: Int64?, endUs: Int64?, crop: [Double]?, upscaleInput: [Int]?, photoModel: Bool,
    done: @escaping ([String: Any]?, String?) -> Void
  ) {
    let job = Job()
    lock.lock(); jobs[id] = job; lock.unlock()
    Task {
      do {
        let out = try await run(job: job, input: input, output: output, hevc: hevc,
                                bitrate: bitrate, width: width, height: height,
                                fps: fps, keepHdr: keepHdr, audioBitrate: audioBitrate,
                                startUs: startUs, endUs: endUs, crop: crop, upscaleInput: upscaleInput,
                                photoModel: photoModel)
        finish(id)
        done(out, nil)
      } catch {
        finish(id)
        try? FileManager.default.removeItem(atPath: output)
        let error = error as NSError
        let code = job.cancelled ? "cancelled" : "export:\(error.domain):\(error.code)"
        NSLog("hayn/video: %@", code)
        done(nil, code)
      }
    }
  }

  private struct Failure: Error { let why: String }

  /// Selects the picture active at each output timestamp, with one input
  /// sample of lookahead. The final sample ends at the requested cut.
  private final class FixedRateVideoSamples {
    private let output: AVAssetReaderOutput
    private let range: CMTimeRange
    private let fps: CMTimeScale
    private var current: CMSampleBuffer?
    private var lookahead: CMSampleBuffer?
    private var index: Int64 = 0
    private var started = false

    init(output: AVAssetReaderOutput, range: CMTimeRange, fps: CMTimeScale) {
      self.output = output
      self.range = range
      self.fps = fps
    }

    func next() throws -> CMSampleBuffer? {
      if !started {
        started = true
        guard let first = output.copyNextSampleBuffer() else {
          throw Failure(why: "no video sample in trim interval")
        }
        lookahead = first
        let delay = CMSampleBufferGetPresentationTimeStamp(first) - range.start
        if delay > .zero {
          index = CMTimeConvertScale(delay, timescale: fps, method: .roundTowardPositiveInfinity).value
        }
      }
      let pts = range.start + CMTime(value: index, timescale: fps)
      guard pts < range.end else { return nil }
      while let sample = lookahead, CMSampleBufferGetPresentationTimeStamp(sample) <= pts {
        current = sample
        lookahead = output.copyNextSampleBuffer()
      }
      guard let current else { throw Failure(why: "no video sample in trim interval") }
      index += 1
      let nextPts = CMTimeMinimum(range.end, range.start + CMTime(value: index, timescale: fps))
      var timing = CMSampleTimingInfo(
        duration: nextPts - pts, presentationTimeStamp: pts, decodeTimeStamp: .invalid
      )
      var timed: CMSampleBuffer?
      let status = CMSampleBufferCreateCopyWithNewTiming(
        allocator: kCFAllocatorDefault, sampleBuffer: current, sampleTimingEntryCount: 1,
        sampleTimingArray: &timing, sampleBufferOut: &timed
      )
      guard status == noErr, let timed else { throw Failure(why: "retime video sample") }
      return timed
    }
  }

  private static func run(
    job: Job, input: String, output: String, hevc: Bool, bitrate: Int,
    width: Int, height: Int, fps: Int, keepHdr: Bool, audioBitrate: Int,
    startUs: Int64?, endUs: Int64?, crop: [Double]?, upscaleInput: [Int]?, photoModel: Bool
  ) async throws -> [String: Any] {
    let asset = AVURLAsset(url: URL(fileURLWithPath: input))
    guard let video = try await asset.loadTracks(withMediaType: .video).first else {
      throw Failure(why: "no video track")
    }
    let audioTracks = try await asset.loadTracks(withMediaType: .audio)
    // Use the presentation ranges so the export includes an audio tail past
    // the last picture. AVAsset.duration can use a different AAC priming delay.
    var sourceEnd = CMTime.zero
    for track in [video] + audioTracks {
      let end = try await track.load(.timeRange).end
      if end.isNumeric { sourceEnd = CMTimeMaximum(sourceEnd, end) }
    }
    guard sourceEnd > .zero else { throw Failure(why: "no playable duration") }
    let transform = try await video.load(.preferredTransform)
    let formats = try await video.load(.formatDescriptions)
    let transfer = formats.first.flatMap {
      CMFormatDescriptionGetExtension($0, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String
    }
    let sourceHdr = transfer == (kCVImageBufferTransferFunction_ITU_R_2100_HLG as String)
      || transfer == (kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String)
    let toSdr = sourceHdr && !keepHdr
    let hdr = sourceHdr && keepHdr && hevc

    let reader = try AVAssetReader(asset: asset)
    let timeRange: CMTimeRange
    if let startUs, let endUs, startUs >= 0, endUs > startUs {
      // A frame's time rounded to a microsecond can come before the frame, or
      // after the one that ends the cut: the reader then gave the frame before
      // first and an extra one last.
      let start = CMTime(value: startUs > 0 ? startUs + 1 : 0, timescale: 1_000_000)
      let end = CMTimeMinimum(CMTime(value: endUs - 1, timescale: 1_000_000), sourceEnd)
      guard end > start else { throw Failure(why: "trim interval") }
      timeRange = CMTimeRange(start: start, end: end)
      reader.timeRange = timeRange
    } else {
      timeRange = CMTimeRange(start: .zero, end: sourceEnd)
    }
    let ext = (output as NSString).pathExtension.lowercased()
    let writer = try AVAssetWriter(outputURL: URL(fileURLWithPath: output),
                                   fileType: ext == "mov" ? .mov : .mp4)
    let usesExplicitTimeline = fps > 0 || (startUs != nil && endUs != nil)
    if usesExplicitTimeline { writer.movieTimeScale = 1_000_000 }

    // A track reader can return the complete coded buffer. Use the compositor
    // when the file already describes a smaller or non-square display area,
    // even if this session only changes compression settings.
    let format = formats.first
    let clean = format.map {
      CMVideoFormatDescriptionGetCleanAperture($0, originIsAtTopLeft: true)
    }
    let presentation = format.map {
      CMVideoFormatDescriptionGetPresentationDimensions(
        $0, usePixelAspectRatio: true, useCleanAperture: true
      )
    }
    var selected = crop
    if selected == nil, let format, let clean, let presentation {
      let encoded = CMVideoFormatDescriptionGetDimensions(format)
      if clean.width != CGFloat(encoded.width) || clean.height != CGFloat(encoded.height)
          || clean.origin != .zero || presentation != clean.size {
        selected = [0, 0, 1, 1]
      }
    }

    // Stored orientation of the planned (shown) size.
    let swaps = abs(transform.b) > 0.5
    let upscale = upscaleInput != nil
    let rendersUpright = toSdr || selected != nil || fps > 0 || upscale
    let (w, h) = (rendersUpright || !swaps) ? (width, height) : (height, width)

    let inputWidth: Int
    let inputHeight: Int
    let model: QuickSRNetVideo?
    if let upscaleInput {
      guard upscaleInput.count == 2, upscaleInput.allSatisfy({ $0 > 0 && $0 <= 1920 }) else {
        throw Failure(why: "upscale dimensions")
      }
      inputWidth = upscaleInput[0]
      inputHeight = upscaleInput[1]
      model = try QuickSRNetVideo(width: inputWidth * 2, height: inputHeight * 2,
                                  photoModel: photoModel)
    } else {
      inputWidth = w
      inputHeight = h
      model = nil
    }
    let videoOut: AVAssetReaderOutput
    if rendersUpright {
      let comp = AVMutableVideoComposition(propertiesOf: asset)
      if toSdr {
        comp.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        comp.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        comp.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
      }
      let crop = selected ?? [0, 0, 1, 1]
      guard crop.count == 4, crop.allSatisfy({ $0.isFinite && (0...1).contains($0) }),
            crop[2] > crop[0], crop[3] > crop[1],
            let clean, let presentation,
            clean.width > 0, clean.height > 0, presentation.width > 0 else {
        throw Failure(why: "crop rectangle")
      }
      let upright = CGAffineTransform(scaleX: presentation.width / clean.width, y: 1)
        .concatenating(transform)
      // AVFoundation has already applied the clean aperture before this
      // layer transform. Its source origin is the clean frame's top left.
      let shown = CGRect(origin: .zero, size: clean.size).applying(upright)
      let rect = CGRect(
        x: shown.minX + crop[0] * shown.width, y: shown.minY + crop[1] * shown.height,
        width: (crop[2] - crop[0]) * shown.width, height: (crop[3] - crop[1]) * shown.height
      )
      let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: video)
      layer.setTransform(
        upright.concatenating(CGAffineTransform(translationX: -rect.minX, y: -rect.minY))
          .concatenating(CGAffineTransform(scaleX: CGFloat(inputWidth) / rect.width, y: CGFloat(inputHeight) / rect.height)),
        at: .zero
      )
      let instruction = AVMutableVideoCompositionInstruction()
      instruction.timeRange = CMTimeRange(start: .zero, end: sourceEnd)
      instruction.layerInstructions = [layer]
      comp.instructions = [instruction]
      comp.renderSize = CGSize(width: inputWidth, height: inputHeight)
      comp.sourceTrackIDForFrameTiming = video.trackID
      let o = AVAssetReaderVideoCompositionOutput(
        videoTracks: [video],
        videoSettings: [kCVPixelBufferPixelFormatTypeKey as String: upscale
          ? kCVPixelFormatType_32BGRA
          : (hdr ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
                 : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)])
      o.videoComposition = comp
      videoOut = o
    } else {
      videoOut = AVAssetReaderTrackOutput(track: video, outputSettings: [
        kCVPixelBufferPixelFormatTypeKey as String: hdr
          ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
          : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
      ])
    }
    videoOut.alwaysCopiesSampleData = false
    guard reader.canAdd(videoOut) else { throw Failure(why: "reader video") }
    reader.add(videoOut)

    var compression: [String: Any] = [
      AVVideoAverageBitRateKey: bitrate,
      AVVideoAllowFrameReorderingKey: true,
    ]
    if fps > 0 { compression[AVVideoExpectedSourceFrameRateKey] = fps }
    if hevc {
      compression[AVVideoProfileLevelKey] = hdr
        ? kVTProfileLevel_HEVC_Main10_AutoLevel as String
        : kVTProfileLevel_HEVC_Main_AutoLevel as String
    } else {
      compression[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel
    }
    var settings: [String: Any] = [
      AVVideoCodecKey: hevc ? AVVideoCodecType.hevc : AVVideoCodecType.h264,
      AVVideoWidthKey: w,
      AVVideoHeightKey: h,
      AVVideoScalingModeKey: AVVideoScalingModeResizeAspect,
      AVVideoCompressionPropertiesKey: compression,
    ]
    if hdr {
      let pq = transfer == (kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String)
      settings[AVVideoColorPropertiesKey] = [
        AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
        AVVideoTransferFunctionKey: pq ? AVVideoTransferFunction_SMPTE_ST_2084_PQ : AVVideoTransferFunction_ITU_R_2100_HLG,
        AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020,
      ]
    } else if toSdr {
      settings[AVVideoColorPropertiesKey] = [
        AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
        AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
        AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
      ]
    } else if let format, let transfer,
              let primaries = CMFormatDescriptionGetExtension(
                format, extensionKey: kCMFormatDescriptionExtension_ColorPrimaries) as? String,
              let matrix = CMFormatDescriptionGetExtension(
                format, extensionKey: kCMFormatDescriptionExtension_YCbCrMatrix) as? String {
      settings[AVVideoColorPropertiesKey] = [
        AVVideoColorPrimariesKey: primaries,
        AVVideoTransferFunctionKey: transfer,
        AVVideoYCbCrMatrixKey: matrix,
      ]
    }
    let videoIn = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
    videoIn.expectsMediaDataInRealTime = false
    if usesExplicitTimeline { videoIn.mediaTimeScale = 1_000_000 }
    if !rendersUpright { videoIn.transform = transform }
    guard writer.canAdd(videoIn) else { throw Failure(why: "writer video") }
    writer.add(videoIn)

    var audioPairs: [(AVAssetReaderTrackOutput, AVAssetWriterInput)] = []
    let selectedAudio = audioBitrate > 0 ? Array(audioTracks.prefix(1)) : audioTracks
    for audio in selectedAudio {
      let fmt = try await audio.load(.formatDescriptions).first
      let o: AVAssetReaderTrackOutput
      let i: AVAssetWriterInput
      if audioBitrate > 0 {
        // Re-encode to AAC at the chosen rate (advanced setting): decode to
        // PCM, keep the source's sample rate and up to two channels.
        let asbd = fmt.flatMap { CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee }
        let rate = asbd.map { $0.mSampleRate } ?? 48000
        let channels = min(Int(asbd?.mChannelsPerFrame ?? 2), 2)
        o = AVAssetReaderTrackOutput(track: audio, outputSettings: [
          AVFormatIDKey: kAudioFormatLinearPCM,
          AVNumberOfChannelsKey: channels,
        ])
        i = AVAssetWriterInput(mediaType: .audio, outputSettings: [
          AVFormatIDKey: kAudioFormatMPEG4AAC,
          AVSampleRateKey: rate,
          AVNumberOfChannelsKey: channels,
          AVEncoderBitRateKey: audioBitrate,
          // Constant: the rate the user picked, not a ceiling (measured: the
          // default spent 38 kbps of 64 on a test tone, docs/27 §5).
          AVEncoderBitRateStrategyKey: AVAudioBitRateStrategy_Constant,
        ])
      } else {
        o = AVAssetReaderTrackOutput(track: audio, outputSettings: nil)
        i = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: fmt)
      }
      i.expectsMediaDataInRealTime = false
      guard reader.canAdd(o), writer.canAdd(i) else {
        throw Failure(why: "audio track cannot be written")
      }
      reader.add(o)
      writer.add(i)
      audioPairs.append((o, i))
    }

    if job.cancelled { throw Failure(why: "cancelled") }
    guard reader.startReading() else { throw reader.error ?? Failure(why: "start reading") }
    guard writer.startWriting() else { throw writer.error ?? Failure(why: "start writing") }
    writer.startSession(atSourceTime: timeRange.start)

    let total = max(timeRange.duration.seconds, 0.001)
    let group = DispatchGroup()
    let videoQueue = DispatchQueue(label: "hayn.video.compress.v")
    let scheduled = fps > 0 ? FixedRateVideoSamples(
      output: videoOut, range: timeRange, fps: CMTimeScale(fps)
    ) : nil
    group.enter()
    videoIn.requestMediaDataWhenReady(on: videoQueue) {
      while videoIn.isReadyForMoreMediaData {
        if job.cancelled { videoIn.markAsFinished(); group.leave(); return }
        let next: CMSampleBuffer?
        do {
          if let scheduled { next = try scheduled.next() }
          else { next = videoOut.copyNextSampleBuffer() }
        } catch {
          job.failVideo(error)
          videoIn.markAsFinished(); group.leave(); return
        }
        guard let sample = next else {
          videoIn.markAsFinished(); group.leave(); return
        }
        let t = CMSampleBufferGetPresentationTimeStamp(sample).seconds
        do {
          let output = try autoreleasepool {
            try model?.upscale(sample, cancelled: { job.cancelled }) ?? sample
          }
          guard videoIn.append(output) else { throw writer.error ?? Failure(why: "append video sample") }
        } catch {
          job.failVideo(error)
          videoIn.markAsFinished(); group.leave(); return
        }
        job.update(min(max((t - timeRange.start.seconds) / total, 0), 1))
      }
    }
    for (o, i) in audioPairs {
      let audioQueue = DispatchQueue(label: "hayn.video.compress.a")
      group.enter()
      i.requestMediaDataWhenReady(on: audioQueue) {
        while i.isReadyForMoreMediaData {
          guard !job.cancelled, let sample = o.copyNextSampleBuffer(), i.append(sample) else {
            i.markAsFinished(); group.leave(); return
          }
        }
      }
    }
    await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
      group.notify(queue: .global()) { c.resume() }
    }
    if job.cancelled {
      reader.cancelReading()
      writer.cancelWriting()
      throw Failure(why: "cancelled")
    }
    if let videoError = job.videoFailure {
      reader.cancelReading()
      writer.cancelWriting()
      throw videoError
    }
    if reader.status == .failed { throw reader.error ?? Failure(why: "read") }
    guard writer.status == .writing else { throw writer.error ?? Failure(why: "write") }
    writer.endSession(atSourceTime: timeRange.end)
    await writer.finishWriting()
    if writer.status != .completed { throw writer.error ?? Failure(why: "write") }
    let size = (try? FileManager.default.attributesOfItem(atPath: output)[.size] as? NSNumber)?.intValue ?? 0
    return ["bytes": size, "width": width, "height": height, "hdr": hdr]
  }
}
