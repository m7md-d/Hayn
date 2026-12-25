import 'dart:io' show Platform;

import 'package:flutter/services.dart';
import 'package:flutter_image_compress/flutter_image_compress.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/core/diagnostics/media_diagnostics.dart';
import 'package:hayn/core/isolates/heavy_work.dart';
import 'package:hayn/features/image_ops/data/image_encoder.dart';
import 'package:hayn/features/image_ops/data/image_probe.dart';
import 'package:hayn/features/image_ops/data/native_image_encoder.dart';
import 'package:hayn/features/image_ops/data/source_facts.dart';
import 'package:hayn/features/image_ops/domain/image_format_policy.dart';
import 'package:hayn/features/settings/providers/preferences_providers.dart';
import 'package:hayn/src/rust/api/codec.dart';
import 'package:hayn/src/rust/api/metadata.dart' show Transplanted;
import 'package:hayn/src/rust/engine/codec.dart';
import 'package:hayn/src/rust/frb_generated.dart';

// RUN-01 step 6 / RUN-02: an encode whose estimate exceeds the memory the
// platform reports is refused before any engine runs, with a diagnosis,
// instead of the system killing the app midway.

/// Any DarkLib call would throw: none may run. Transcodes are recorded.
class _Api extends Fake implements DarkLibApi {
  final transcodes = <CodecFormat>[];
  final depths = <int>[];

  /// G2: what DarkLib writes the metadata onto, and its answer.
  final transplanted = <(List<int>, List<int>)>[];
  Uint8List Function(List<int> target)? onTransplant;
  final undated = <List<int>>[];

  @override
  Future<Transplanted> crateApiMetadataTransplantMetadata({
    required List<int> source,
    required List<int> target,
  }) async {
    transplanted.add((source, target));
    return Transplanted(bytes: onTransplant!(target), dropped: const []);
  }

  @override
  Future<Uint8List> crateApiMetadataStripDates({
    required List<int> bytes,
  }) async {
    undated.add(bytes);
    return Uint8List.fromList([...bytes, 0xDA]);
  }

  @override
  Future<Transcoded> crateApiCodecTranscode({
    required List<int> bytes,
    required CodecFormat format,
    required int quality,
    required int maxEdge,
    required bool keepMetadata,
    required int bitDepth,
  }) async {
    transcodes.add(format);
    depths.add(bitDepth);
    throw 'unsupported';
  }
}

/// The plugin: what it was asked to encode.
class _Plugin extends FlutterImageCompressPlatform {
  final calls = <CompressFormat>[];

  @override
  Future<Uint8List> compressWithList(
    Uint8List image, {
    int minWidth = 1920,
    int minHeight = 1080,
    int quality = 95,
    int rotate = 0,
    int inSampleSize = 1,
    bool autoCorrectionAngle = true,
    CompressFormat format = CompressFormat.jpeg,
    bool keepExif = false,
  }) async {
    calls.add(format);
    return Uint8List(0);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final api = _Api();
  setUpAll(() => DarkLib.initMock(api: api));
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const channel = MethodChannel('hayn/metadata');
  final calls = <String>[];
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  const giant = SourceFacts(
    alpha: false,
    directHdr: false,
    gainMap: false,
    width: 16128,
    height: 12096,
  );

  test('a 200 MP PNG with 1 GB free is refused before any engine', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      return call.method == 'memoryInfo'
          ? {'available': 1 << 30, 'threshold': 200 << 20}
          : null;
    });
    await expectLater(
      ImageEncoder.encode(
        source: Uint8List(16),
        target: DefaultFormat.png,
        quality: 90,
        facts: giant,
        keepMetadata: false,
      ),
      throwsA(
        isA<ImageEncodingFailure>().having(
          (e) => e.diagnostics.map((d) => d.code),
          'diagnosis',
          contains(MediaDiagnosticCode.insufficientMemory),
        ),
      ),
    );
    expect(calls, ['memoryInfo'], reason: 'no engine was asked');
  });

  test(
    'a 10-bit HEIC of an 8-bit source off Android uses bounded tiles when opaque SDR, and 16-bit redraw when alpha/gain-map',
    () {
      int mb(SourceFacts f, int bitDepth) =>
          ImageEncoder.memoryEstimate(
            f,
            DefaultFormat.heic,
            0,
            bitDepth: bitDepth,
          ) >>
          20;
      // Opaque SDR uses 512×512 VideoToolbox Main10 tiles (~2 B/px).
      expect(mb(giant, 10), lessThanOrEqualTo(3 * mb(giant, 8)));
      // Alpha or gain-map sources fall back to ImageIO's 16-bit full redraw (16 B/px).
      const giantAlpha = SourceFacts(
        alpha: true,
        directHdr: false,
        gainMap: false,
        width: 16128,
        height: 12096,
      );
      expect(
        mb(giantAlpha, 10),
        greaterThan(8 * mb(giantAlpha, 8)),
        reason: 'transparent 10-bit HEIC falls back to 16-bit redraw',
      );
    },
  );

  test('estimates: HEIC in bands, the others whole', () {
    int mb(DefaultFormat f) => ImageEncoder.memoryEstimate(giant, f, 0) >> 20;
    expect(mb(DefaultFormat.heic), lessThan(mb(DefaultFormat.jpeg)));
    expect(mb(DefaultFormat.png), greaterThan(1000));
  });

  // G1: an unknown size counted as nothing, so the job ran past any memory
  // limit; now it plans for the largest image a decoder takes.
  test('an unknown, empty or huge size is never planned as nothing', () {
    int estimate(int? w, int? h) => ImageEncoder.memoryEstimate(
      SourceFacts.sdr(alpha: false, width: w, height: h),
      DefaultFormat.png,
      1 << 20,
    );
    final largest = estimate(16384, 16384); // 2^28 px, the decoders' cap
    for (final (w, h) in [
      (null, null),
      (4000, null),
      (null, 3000),
      (0, 3000),
    ]) {
      expect(estimate(w, h), largest, reason: '$w×$h');
    }
    expect(estimate(4000, 3000), lessThan(largest));
    expect(ImageFormatPolicy.plannedPixels(0xFFFFFFFF, 0xFFFFFFFF), 1 << 48);
  });

  // G1 review: sides clamped to 2^31 gave 2^62 pixels, which wrapped to a
  // negative estimate at 2 B/px and to 0 at 4, 8 or 16.
  test('sides past any decoder plan a huge positive estimate', () {
    const huge = SourceFacts(
      alpha: false,
      directHdr: false,
      gainMap: false,
      width: 0xFFFFFFFF,
      height: 0xFFFFFFFF,
      bitDepth: 8,
    );
    final android = NativeImageEncoder.onAndroid;
    addTearDown(() => NativeImageEncoder.onAndroid = android);
    for (final onAndroid in [false, true]) {
      NativeImageEncoder.onAndroid = onAndroid;
      for (final (target, bitDepth, source) in [
        (DefaultFormat.heic, 10, SniffedFormat.jpeg), // 2 B/px off Android
        (DefaultFormat.heic, 10, SniffedFormat.png), // 16 B/px off Android
        (DefaultFormat.avif, 0, SniffedFormat.avif),
        (DefaultFormat.jpeg, 0, SniffedFormat.jpeg),
        (DefaultFormat.webp, 0, SniffedFormat.png),
      ]) {
        for (final route in JpegRoute.values) {
          final bytes = ImageEncoder.memoryEstimate(
            huge,
            target,
            1 << 20,
            jpegRoute: route,
            bitDepth: bitDepth,
            source: source,
          );
          expect(
            bytes,
            greaterThanOrEqualTo(1 << 48),
            reason:
                '$target $bitDepth-bit from $source, $route, '
                'android $onAndroid',
          );
        }
      }
    }
  });

  // IMG-83: 8 B/px whatever the picture. The highest peaks of the two phones
  // (integration_test/avif_memory_test.dart, 2026-12-24), less twice the
  // source, which the estimate adds itself.
  test('an AVIF reserves what the phones used for it', () {
    for (final (mp, source, depth, used) in [
      (12, SniffedFormat.jpeg, 8, 9.4),
      (12, SniffedFormat.jpeg, 10, 15.7),
      (12, SniffedFormat.heic, 8, 15.5),
      (12, SniffedFormat.heic, 10, 21.0),
      (12, SniffedFormat.png, 10, 14.7),
      (12, SniffedFormat.avif, 8, 13.6),
      (12, SniffedFormat.avif, 10, 16.3),
      (48, SniffedFormat.jpeg, 10, 7.3),
      (48, SniffedFormat.heic, 10, 14.0),
    ]) {
      int estimate({int? chosen, bool? alpha = false}) =>
          ImageEncoder.memoryEstimate(
            SourceFacts(
              alpha: alpha,
              directHdr: false,
              gainMap: false,
              width: mp * 1000,
              height: 1000,
              bitDepth: depth,
            ),
            DefaultFormat.avif,
            0,
            bitDepth: chosen ?? depth,
            source: source,
          );
      final reason = '$mp MP $source, $depth bits';
      expect(estimate(), greaterThan(used * mp * 1e6), reason: reason);
      // "Match" reserves for the depth it writes.
      expect(estimate(chosen: 0), estimate(), reason: reason);
      // A transparent picture is never written in cells.
      expect(
        estimate(alpha: true),
        mp == 12 ? estimate() : greaterThan(estimate()),
        reason: reason,
      );
    }
  });

  test('Android HDR admits a full decode before a tiled HEIC encode', () {
    final previousAndroid = NativeImageEncoder.onAndroid;
    NativeImageEncoder.onAndroid = true;
    addTearDown(() => NativeImageEncoder.onAndroid = previousAndroid);
    const hdr = SourceFacts(
      alpha: false,
      directHdr: true,
      gainMap: false,
      width: 4000,
      height: 3000,
    );
    for (final source in [SniffedFormat.heic, SniffedFormat.avif]) {
      expect(
        ImageEncoder.memoryEstimate(hdr, DefaultFormat.heic, 0, source: source),
        greaterThanOrEqualTo(4000 * 3000 * 8),
      );
    }
  });

  // RV-03: Auto admitted for HEIC (a byte a pixel) fell back to WebP (17) in
  // the same admission. A fallback now runs only if its own estimate fits.
  test('a fallback costlier than the room left is skipped, not run', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      // 600 MB to use: HEIC (60 MB) and JPEG (540 MB) fit, WebP (1 GB) not.
      return call.method == 'memoryInfo'
          ? {'available': 700 << 20, 'threshold': 100 << 20}
          : null;
    });
    api.transcodes.clear();
    const photo = SourceFacts(
      alpha: false,
      directHdr: false,
      gainMap: false,
      width: 7746,
      height: 7746,
    );
    ImageEncodingFailure? failure;
    try {
      await ImageEncoder.encode(
        source: Uint8List(16),
        target: DefaultFormat.heic,
        allowFormatFallback: true,
        quality: 80,
        facts: photo,
        keepMetadata: false,
      );
    } on ImageEncodingFailure catch (e) {
      failure = e; // no engine here
    }
    expect(
      failure!.diagnostics.map((d) => d.code),
      contains(MediaDiagnosticCode.insufficientMemory),
    );
    expect(api.transcodes, isNot(contains(CodecFormat.webp)));
  });

  // IMG-83: Auto is AVIF now, and a phone with no room for it still has some
  // for HEIC in bands. An AVIF the user chose stays refused.
  test('Auto goes on to HEIC where an AVIF does not fit', () async {
    final asked = <Object?>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'encodeImage') {
        asked.add((call.arguments as Map)['format']);
      }
      // 200 MB to use: 48 MP is 384 MB as AVIF and 48 MB as HEIC.
      return call.method == 'memoryInfo'
          ? {'available': 300 << 20, 'threshold': 100 << 20}
          : null;
    });
    for (final auto in [true, false]) {
      asked.clear();
      api.transcodes.clear();
      await expectLater(
        ImageEncoder.encode(
          source: Uint8List(16),
          target: DefaultFormat.avif,
          allowFormatFallback: auto,
          quality: 80,
          facts: const SourceFacts(
            alpha: false,
            directHdr: false,
            gainMap: false,
            width: 8000,
            height: 6000,
            bitDepth: 8,
          ),
          keepMetadata: false,
        ),
        throwsA(isA<ImageEncodingFailure>()), // no engine here
      );
      expect(asked, auto ? contains('heic') : isEmpty);
      expect(api.transcodes, isNot(contains(CodecFormat.avif)));
    }
  });

  test(
    "within the caller's admission an encode does not queue again",
    () async {
      final old = HeavyWork.instance;
      addTearDown(() => HeavyWork.instance = old);
      HeavyWork.instance = HeavyWork(
        memory: () async => null,
        maxConcurrent: 1,
      );
      final ticket = HeavyWorkTicket();
      final result = HeavyWork.instance.run(
        estimateBytes: 0,
        ticket: ticket,
        body: () => ImageEncoder.encode(
          source: Uint8List(16),
          target: DefaultFormat.png,
          quality: 90,
          facts: const SourceFacts.sdr(alpha: false),
          keepMetadata: false,
          ticket: ticket,
          withinAdmission: true,
        ),
      );
      // A nested admission would wait for its own holder forever.
      await expectLater(
        result.timeout(const Duration(seconds: 5)),
        throwsA(isA<ImageEncodingFailure>()),
      );
    },
  );

  // IMG-23 (user decision 2026-10-09): "match" is the depth of the image the
  // user picked. DarkLib got 0 and wrote its default, 10, for an 8-bit JPEG.
  test('"match" gives the engine the source\'s depth', () async {
    messenger.setMockMethodCallHandler(channel, (_) async => null);
    for (final (source, want) in [(8, 8), (10, 10), (16, 10), (null, 8)]) {
      api.depths.clear();
      try {
        await ImageEncoder.encode(
          source: Uint8List(16),
          target: DefaultFormat.avif,
          quality: 80,
          facts: SourceFacts(
            alpha: false,
            directHdr: false,
            gainMap: false,
            bitDepth: source,
          ),
          keepMetadata: false,
        );
      } on ImageEncodingFailure {
        // No engine here; what it was given is the point.
      }
      expect(api.depths.first, want, reason: 'source $source');
    }
    expect(ImageEncoder.depthFor(8, const SourceFacts.sdr(alpha: false)), 8);
    expect(
      ImageEncoder.depthFor(
        0,
        const SourceFacts(
          alpha: false,
          directHdr: false,
          gainMap: false,
          bitDepth: 10,
        ),
      ),
      10,
    );
  });

  // G2: ImageIO's full-frame 16-bit redraw after the VideoToolbox tiles
  // failed ran under the tiles' admission (2 B/px), up to 50 MP; and a
  // null from ImageIO fell through to the plugin's full decode.
  group('a 48 MP 10-bit HEIC admitted for the tiles', () {
    const photo = SourceFacts(
      alpha: false,
      directHdr: false,
      gainMap: false,
      bitDepth: 8,
      width: 8000,
      height: 6000,
    );
    final jpeg = Uint8List.fromList([0xFF, 0xD8, 0xFF, ...List.filled(29, 7)]);
    late List<Map<Object?, Object?>> encodes;
    late _Plugin plugin;

    void phone({required int room, required bool refuse}) {
      encodes = [];
      messenger.setMockMethodCallHandler(channel, (call) async {
        switch (call.method) {
          case 'memoryInfo':
            return {'available': room + (100 << 20), 'threshold': 100 << 20};
          case 'encodeImage':
            final args = call.arguments as Map<Object?, Object?>;
            encodes.add(args);
            // The tiles failed: ImageIO would redraw the whole frame.
            if (refuse && args['fullFrame'] == false) {
              throw PlatformException(code: 'needsFullFrame');
            }
            return null;
        }
        return null;
      });
    }

    Future<ImageEncodingFailure> encode() async {
      try {
        await ImageEncoder.encode(
          source: jpeg,
          target: DefaultFormat.heic,
          quality: 80,
          facts: photo,
          keepMetadata: false,
          bitDepth: 10,
        );
      } on ImageEncodingFailure catch (e) {
        return e;
      }
      fail('no engine here');
    }

    setUp(() {
      NativeImageEncoder.onAndroid = false;
      final old = FlutterImageCompressPlatform.instance;
      FlutterImageCompressPlatform.instance = plugin = _Plugin();
      addTearDown(() => FlutterImageCompressPlatform.instance = old);
    });
    tearDown(() => NativeImageEncoder.onAndroid = Platform.isAndroid);

    test('the estimates: tiles, then the full frame', () {
      int mb({required bool fullFrame}) =>
          ImageEncoder.memoryEstimate(
            photo,
            DefaultFormat.heic,
            jpeg.length,
            bitDepth: 10,
            source: SniffedFormat.jpeg,
            fullFrame: fullFrame,
          ) >>
          20;
      expect(mb(fullFrame: false), 91); // 2 B/px
      expect(mb(fullFrame: true), 732); // 16 B/px, D-RAM unchanged
    });

    test('with too little room no redraw and no plugin start', () async {
      phone(room: 300 << 20, refuse: true);
      final failure = await encode();
      expect(encodes.map((e) => e['fullFrame']), [false]);
      expect(plugin.calls, isEmpty, reason: 'the plugin decodes the frame');
      expect(
        failure.diagnostics.map((d) => d.code),
        contains(MediaDiagnosticCode.insufficientMemory),
      );
    });

    test('with room the redraw is asked for once admitted', () async {
      phone(room: 1 << 30, refuse: true);
      await encode();
      expect(encodes.map((e) => e['fullFrame']), [false, null]);
    });

    test('a null from ImageIO does not start the plugin', () async {
      phone(room: 300 << 20, refuse: false);
      await encode();
      expect(encodes, hasLength(1));
      expect(plugin.calls, isEmpty);
    });

    // G2 (user decision 2026-12-20): ImageIO refusing the metadata copy after
    // the tiles is a metadata failure: DarkLib writes the metadata into the
    // tiles' container, and nothing is redrawn.
    group('metadata refused after the tiles', () {
      final tiles = Uint8List.fromList([
        ...[0, 0, 0, 24],
        ...'ftypheic'.codeUnits,
        ...[0, 0, 0, 0],
        ...'mif1heic'.codeUnits,
      ]);
      setUp(() {
        api.transplanted.clear();
        api.undated.clear();
        encodes = [];
        messenger.setMockMethodCallHandler(channel, (call) async {
          switch (call.method) {
            // Room for the tiles only: a redraw would be refused.
            case 'memoryInfo':
              return {'available': 400 << 20, 'threshold': 100 << 20};
            case 'encodeImage':
              encodes.add(call.arguments as Map<Object?, Object?>);
              throw PlatformException(code: 'metadataPending', details: tiles);
          }
          return null;
        });
      });

      Future<Object> keepingInfo() async {
        try {
          return await ImageEncoder.encode(
            source: jpeg,
            target: DefaultFormat.heic,
            quality: 80,
            facts: photo,
            keepMetadata: true,
            // Swift's own copy, which drops the dates (IMG-12).
            keepOriginalTime: false,
            bitDepth: 10,
          );
        } on ImageEncodingFailure catch (e) {
          return e;
        }
      }

      test('DarkLib writes it, the dates go, nothing is redrawn', () async {
        api.onTransplant = (target) => Uint8List.fromList([...target, 0xE1]);
        final out = await keepingInfo();
        expect(out, isA<EncodedImage>());
        expect((out as EncodedImage).bytes, [...tiles, 0xE1, 0xDA]);
        expect(api.transplanted.single.$1, jpeg);
        expect(api.transplanted.single.$2, tiles);
        expect(api.undated, hasLength(1));
        expect(encodes.map((e) => e['fullFrame']), [false], reason: 'redrawn');
        expect(
          MediaDiagnostics.recent.map((d) => d.code),
          contains(MediaDiagnosticCode.metadataByDarkLib),
        );
      });

      test('DarkLib cannot either: the encode fails, no file', () async {
        api.onTransplant = (_) => throw 'unsupported';
        final out = await keepingInfo();
        expect(out, isA<ImageEncodingFailure>());
        expect(encodes, hasLength(1), reason: 'redrawn');
        expect(plugin.calls, isEmpty);
      });
    });
  });

  // AUD-58: DarkLib decodes it whole for the encoders that read it through
  // Android. The rest decode it themselves and keep their own estimate.
  test('a transparent AVIF on Android needs more on its way to HEIC, PNG', () {
    NativeImageEncoder.onAndroid = true;
    addTearDown(() => NativeImageEncoder.onAndroid = false);
    int perPixel(DefaultFormat target, {required bool alpha}) =>
        ImageEncoder.memoryEstimate(
          SourceFacts.sdr(alpha: alpha, width: 1000, height: 1000),
          target,
          0,
          source: SniffedFormat.avif,
        ) ~/
        1000000;
    for (final target in [DefaultFormat.heic, DefaultFormat.png]) {
      expect(perPixel(target, alpha: true), 16);
      expect(perPixel(target, alpha: false), lessThan(16));
    }
    expect(
      perPixel(DefaultFormat.jpeg, alpha: true),
      perPixel(DefaultFormat.jpeg, alpha: false),
    );
  });
}
