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

    // Cheap byte-size lookup for the media index. The Dart side
    // (MediaSizeChannel) treats any id we don't return as "fall back to the
    // slow path", so a failure here only costs speed, never correctness.
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "HaynMediaSize") {
      let channel = FlutterMethodChannel(
        name: "hayn/media_size",
        binaryMessenger: registrar.messenger()
      )
      channel.setMethodCallHandler { call, result in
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
          let data = typed.data
          DispatchQueue.global(qos: .userInitiated).async {
            let out = ImageEncoderNative.encode(
              data, format: format, quality: quality,
              keepMetadata: keepMetadata, keepOriginalTime: keepTime,
              targetDepth: bitDepth, toSdr: toSdr,
              bakeOrientation: bakeOrientation)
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
              toSdr: toSdr)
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
          let data = typed.data
          DispatchQueue.global(qos: .userInitiated).async {
            let out = RegionCropperNative.crop(
              data, rotationQuarters: rot, flipH: flipH, flipV: flipV,
              fl: fl, ft: ft, fw: fw, fh: fh,
              format: format, quality: quality,
              targetDepth: bitDepth, toSdr: toSdr)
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
            result(false)
            return
          }
          InPlaceEditorNative.edit(id: id, bytes: typed.data, format: format) { ok in
            DispatchQueue.main.async { result(ok) }
          }
        case "readCurrentAssetBytes":
          guard let id = args?["id"] as? String else {
            result(nil)
            return
          }
          InPlaceEditorNative.readCurrentBytes(id: id) { data in
            DispatchQueue.main.async {
              result(data.map { FlutterStandardTypedData(bytes: $0) })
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
            let opened = RegionDecodersNative.open(path: path, orientation: orientation)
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

    // Read-only technical probe for a video asset (codec / fps / frame count),
    // which photo_manager doesn't expose. Offline only — never pulls from
    // iCloud. Returns nil for non-videos or anything not locally available.
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "HaynVideoProbe") {
      let channel = FlutterMethodChannel(
        name: "hayn/video",
        binaryMessenger: registrar.messenger()
      )
      channel.setMethodCallHandler { call, result in
        guard call.method == "probe" else {
          result(FlutterMethodNotImplemented)
          return
        }
        let id = (call.arguments as? [String: Any])?["id"] as? String ?? ""
        DispatchQueue.global(qos: .userInitiated).async {
          let info = VideoProbe.probe(id)
          DispatchQueue.main.async { result(info) }
        }
      }
    }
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
    options.deliveryMode = .fastFormat

    let semaphore = DispatchSemaphore(value: 0)
    var out: [String: Any]?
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
      out = ["codec": codec, "fps": fps, "frames": frames]
    }
    // Bounded wait so a stuck request can't hang the worker forever.
    _ = semaphore.wait(timeout: .now() + 8)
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
private enum ImageEncoderNative {
  static func encode(
    _ data: Data, format: String, quality: Int, keepMetadata: Bool,
    keepOriginalTime: Bool, targetDepth: Int, toSdr: Bool,
    bakeOrientation: Bool = false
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
    let wantTiledHeic10 = targetDepth == 10 && format.lowercased() == "heic"
      && image.bitsPerComponent <= 8 && !hasAlpha0 && !hasGainMap0
    if wantTiledHeic10 {
      let srcOri =
        (srcProps?[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
      if let tiled = HeicTilesNative.encode(
        source: source, srcProps: srcProps, cropRect: nil,
        orientation: srcOri, quality: quality, tenBit: true
      ) {
        if !keepMetadata {
          NSLog("hayn/encode: tiled-heic10 q\(quality) ori\(srcOri) "
            + "\(data.count) → \(tiled.count)")
          return tiled
        }
        if let withMeta = Self.copyMetadataLossless(
          from: srcProps, onto: tiled, keepOriginalTime: keepOriginalTime
        ) {
          NSLog("hayn/encode: tiled-heic10+meta q\(quality) ori\(srcOri) "
            + "keepTime:\(keepOriginalTime) \(data.count) → \(withMeta.count)")
          return withMeta
        }
      }
      // If VideoToolbox Main10 failed (e.g. unsupported runtime), fall back
      // to ImageIO redraw16Bit below.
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
    let props = Self.buildProperties(
      srcProps, quality: q,
      keepMetadata: keepMetadata, keepOriginalTime: keepOriginalTime,
      bakeOrientation: bakeOrientation)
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
          CGImageDestinationAddAuxiliaryDataInfo(dest, auxType, aux)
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

  /// Losslessly copies EXIF/GPS/TIFF/IPTC properties from [srcProps] onto an
  /// already-encoded image container (e.g. tiled HEIC) without re-encoding pixels.
  static func copyMetadataLossless(
    from srcProps: [CFString: Any]?, onto target: Data, keepOriginalTime: Bool
  ) -> Data? {
    guard let src = srcProps,
          let targetSrc = CGImageSourceCreateWithData(target as CFData, nil),
          let uti = CGImageSourceGetType(targetSrc) else { return nil }
    let out = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(out as CFMutableData, uti, 1, nil) else {
      return nil
    }
    var props: [CFString: Any] = [kCGImageDestinationMergeMetadata: true]
    for (k, v) in src {
      // Never overwrite dimensions, orientation (already encoded via irot), or colour profile.
      if k == kCGImagePropertyPixelWidth || k == kCGImagePropertyPixelHeight ||
         k == kCGImagePropertyOrientation || k == kCGImagePropertyProfileName ||
         k == kCGImagePropertyDepth || k == kCGImagePropertyHasAlpha {
        continue
      }
      props[k] = v
    }
    if var tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
      tiff[kCGImagePropertyTIFFOrientation] = 1
      props[kCGImagePropertyTIFFDictionary] = tiff
    }
    if !keepOriginalTime { Self.removeDateTags(&props) }
    var err: Unmanaged<CFError>?
    guard CGImageDestinationCopyImageSource(dest, targetSrc, props as CFDictionary, &err) else {
      return nil
    }
    let result = out as Data
    return result.isEmpty ? nil : result
  }

  /// Losslessly removes in-file date/time fields from an encoded image while
  /// leaving pixels, colour profile, camera info, GPS and orientation intact.
  static func stripDatesLossless(_ data: Data) -> Data? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
          let uti = CGImageSourceGetType(source),
          var props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
      return nil
    }
    Self.removeDateTags(&props)
    props[kCGImageDestinationMergeMetadata] = true
    let out = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(out as CFMutableData, uti, 1, nil) else {
      return nil
    }
    var err: Unmanaged<CFError>?
    guard CGImageDestinationCopyImageSource(dest, source, props as CFDictionary, &err) else {
      return nil
    }
    let result = out as Data
    return result.isEmpty ? nil : result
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
    _ data: Data, keepMetadata: Bool, keepOriginalTime: Bool, toSdr: Bool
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
    if orientation == 1 {
      upright = image
    } else if let baked = Self.bake(image, exifOrientation: orientation) {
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
  static func bake(_ image: CGImage, exifOrientation o: Int) -> CGImage? {
    if o == 1 { return image }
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
      data: nil, width: outW, height: outH, bitsPerComponent: bpc,
      bytesPerRow: 0, space: space, bitmapInfo: bitmap
    ) else {
      return nil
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
      return image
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
    let depth = (props[kCGImagePropertyDepth] as? NSNumber)?.intValue ?? 8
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

      guard let resource = primary,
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
    var width: Int { (5...8).contains(orientation) ? storedH : storedW }
    var height: Int { (5...8).contains(orientation) ? storedW : storedH }

    let decodeLock = NSLock()
    var fullImage: CGImage?
    var fullDraws = 0
    var subsampled: [Int: CGImage] = [:]
    var closed = false

    init(path: String, source: CGImageSource, isHeic: Bool,
         storedW: Int, storedH: Int, orientation: Int) {
      self.path = path
      self.source = source
      self.isHeic = isHeic
      self.storedW = storedW
      self.storedH = storedH
      self.orientation = orientation
    }

    func lazyFull() -> CGImage? {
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

    func lazySubsampled(_ factor: Int) -> CGImage? {
      let f = factor >= 8 ? 8 : (factor >= 4 ? 4 : 2)
      if let cached = subsampled[f] { return cached }
      let opts: [CFString: Any] = [
        kCGImageSourceShouldCache: false,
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
      decodeLock.unlock()
      try? FileManager.default.removeItem(atPath: path)
    }
  }

  static func open(path: String, orientation: Int) -> [String: Any]? {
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
      storedW: pw, storedH: ph, orientation: ori)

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
    entry.decodeLock.unlock()

    guard let piece = cropped else { return nil }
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

  static func encode(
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
    let cols = (w + tileSize - 1) / tileSize
    let rows = (h + tileSize - 1) / tileSize
    if w < 1 || h < 1 || rows > maxGrid || cols > maxGrid || w > 65535 || h > 65535 {
      return nil
    }

    let cs = (fullImg.colorSpace?.model == .rgb ? fullImg.colorSpace : nil)
      ?? CGColorSpace(name: CGColorSpace.sRGB)!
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
    VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: profile)
    VTSessionSetProperty(session, key: kVTCompressionPropertyKey_Quality, value: NSNumber(value: q))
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
      // Periodically refresh lazy HEIC CGImage so ImageIO's tile cache stays flat.
      if isHeicSrc && row > 0 && row % 4 == 0 {
        if let fresh = CGImageSourceCreateImageAtIndex(source, 0, lazyOpts as CFDictionary) {
          fullImg = fresh
        }
      }
      let ty = ry + row * tileSize
      let th = min(tileSize, ry + h - ty)
      for col in 0..<cols {
        // When mirroring horizontally, walk columns from right to left and flip each tile.
        let srcColX: Int
        let tw: Int
        if mirror {
          let dstRight = min(w, (col + 1) * tileSize)
          let dstLeft = col * tileSize
          tw = dstRight - dstLeft
          srcColX = rx + (w - dstRight)
        } else {
          srcColX = rx + col * tileSize
          tw = min(tileSize, rx + w - srcColX)
        }
        guard let tileImg = fullImg.cropping(
          to: CGRect(x: srcColX, y: ty, width: tw, height: th)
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
          var len = 0
          var ptr: UnsafeMutablePointer<Int8>?
          if CMBlockBufferGetDataPointer(
            block, atOffset: 0, lengthAtOffsetOut: nil,
            totalLengthOut: &len, dataPointerOut: &ptr
          ) == noErr, let p = ptr {
            encoded = Data(bytes: p, count: len)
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
    format: String, quality: Int, targetDepth: Int, toSdr: Bool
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
    let hasAlphaProp = (props[kCGImagePropertyHasAlpha] as? NSNumber)?.boolValue ?? false

    // Giant opaque HEIC (or any opaque 10-bit HEIC crop): tile-encode directly
    // from stored pixels with VideoToolbox + irot/mirror — bounded memory even
    // for a full-frame 200 MP 90° rotation!
    if fmt == "heic" && !hasAlphaProp && !toSdr && (outPixels > 16_000_000 || targetDepth == 10) {
      let srcDepth = (props[kCGImagePropertyDepth] as? NSNumber)?.intValue ?? 8
      let tenBit = targetDepth == 10 || (targetDepth == 0 && srcDepth > 8)
      if let tiled = HeicTilesNative.encode(
        source: source, srcProps: props, cropRect: cropRect,
        orientation: combinedOri, quality: quality, tenBit: tenBit
      ) {
        NSLog("hayn/crop: tiled-heic \(cw)x\(ch) depth:\(tenBit ? 10 : 8) ori:\(combinedOri) → \(tiled.count)")
        return tiled
      }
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
  static func edit(
    id: String, bytes: Data, format: String, completion: @escaping (Bool) -> Void
  ) {
    let fmt = format.lowercased()
    let targetType: UTType
    switch fmt {
    case "jpeg", "jpg":
      targetType = .jpeg
    case "heic":
      if #available(iOS 17.0, *) {
        targetType = .heic
      } else {
        NSLog("hayn/inplace: HEIC in-place requires iOS 17+")
        completion(false)
        return
      }
    default:
      NSLog("hayn/inplace: unsupported UTType for format \(fmt)")
      completion(false)
      return
    }

    guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else {
      NSLog("hayn/inplace: asset not found \(id)")
      completion(false)
      return
    }
    if asset.mediaSubtypes.contains(.photoLive) {
      NSLog("hayn/inplace: Live Photo in-place edit skipped")
      completion(false)
      return
    }

    let opts = PHContentEditingInputRequestOptions()
    opts.isNetworkAccessAllowed = false
    opts.canHandleAdjustmentData = { _ in true }
    asset.requestContentEditingInput(with: opts) { input, _ in
      guard let input = input else {
        NSLog("hayn/inplace: nil PHContentEditingInput")
        completion(false)
        return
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
          NSLog("hayn/inplace: write failed: \(error)")
          completion(false)
          return
        }
        PHPhotoLibrary.shared().performChanges({
          let req = PHAssetChangeRequest(for: asset)
          req.contentEditingOutput = output
        }) { ok, err in
          if !ok {
            NSLog("hayn/inplace: performChanges failed: \(String(describing: err))")
          }
          completion(ok)
        }
      }
    }
  }

  /// Reads the current edited rendition (`.fullSizePhoto`) directly when an
  /// asset has non-destructive adjustments, so re-editing starts from the
  /// edited bytes rather than the unedited original (`photo_manager.originBytes`).
  /// Returns nil when the asset has no `.fullSizePhoto` (unedited).
  static func readCurrentBytes(id: String, completion: @escaping (Data?) -> Void) {
    guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else {
      completion(nil)
      return
    }
    let resources = PHAssetResource.assetResources(for: asset)
    guard let edited = resources.first(where: { $0.type == .fullSizePhoto }) else {
      completion(nil)
      return
    }
    let opts = PHAssetResourceRequestOptions()
    opts.isNetworkAccessAllowed = false
    let buf = NSMutableData()
    PHAssetResourceManager.default().requestData(
      for: edited,
      options: opts,
      dataReceivedHandler: { chunk in buf.append(chunk) },
      completionHandler: { err in
        if let err = err {
          NSLog("hayn/inplace: readCurrentBytes failed: \(err)")
          completion(nil)
          return
        }
        let data = buf as Data
        completion(data.isEmpty ? nil : data)
      }
    )
  }
}
