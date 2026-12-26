import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_image_compress/flutter_image_compress.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/core/darklib/darklib.dart';
import 'package:hayn/core/diagnostics/media_diagnostics.dart';
import 'package:hayn/features/image_ops/data/image_encoder.dart';
import 'package:hayn/features/image_ops/data/image_probe.dart';
import 'package:hayn/features/image_ops/data/native_image_encoder.dart';
import 'package:hayn/features/image_ops/data/source_facts.dart';
import 'package:hayn/features/settings/providers/preferences_providers.dart';
import 'package:hayn/src/rust/api/codec.dart';
import 'package:hayn/src/rust/api/metadata.dart';
import 'package:hayn/src/rust/engine/metadata.dart';
import 'package:hayn/src/rust/frb_generated.dart';

import 'support/encoded_headers.dart';

// Android's HEIC and JPEG never come from flutter_image_compress (IMG-24):
// it decodes into RGB_565 (banding in every output) and hands HeifWriter a GL
// texture that crashed the GPU driver at an odd width. HEIC comes from bands
// and tiles at every size (RUN-01 step 5, once giant images only), JPEG from
// the platform decoder's 8-bit pixels and Bitmap.compress. DarkLib carries
// the source's profile and on request its metadata (IMG-22). A JPEG source
// goes to DarkLib's streaming re-encode instead, at every size (RUN-01 step
// 6, user decision 2026-10-09); the platform path takes the rest, and what
// the stream declines.

class _Api extends Fake implements DarkLibApi {
  final metadataCalls = <String>[];
  List<MetaKind> dropped = const [];

  /// The depth an output's header reports; null: no header read.
  int? writtenDepth;

  @override
  Future<Facts> crateApiInspectInspectImage({required List<int> bytes}) async {
    final depth = writtenDepth;
    if (depth == null) throw 'malformed: test';
    return Facts(
      transfer: Transfer.noHdrSignal,
      gainMap: Presence.absent,
      alpha: Presence.absent,
      width: 16,
      height: 12,
      orientation: 0,
      bitDepth: depth,
    );
  }

  final reencodeQualities = <int>[];
  String? reencodeError;

  @override
  Future<Uint8List> crateApiCodecJpegReencode({
    required List<int> bytes,
    required int quality,
  }) async {
    reencodeQualities.add(quality);
    if (reencodeError case final e?) throw e;
    return encodedHeader(DefaultFormat.jpeg);
  }

  static final png = Uint8List.fromList([137, 80, 78, 71, 13, 10, 26, 10, 9]);
  final resizes = <(int, int)>[];

  @override
  Future<Uint8List> crateApiCodecResizeToPng({
    required List<int> bytes,
    required int width,
    required int height,
    required bool whole,
  }) async {
    resizes.add((width, height));
    return png;
  }

  @override
  Future<Uint8List> crateApiCodecJpegFromPngFile({
    required String path,
    required int quality,
  }) async => File(path).readAsBytesSync().length == png.length
      ? encodedHeader(DefaultFormat.jpeg)
      : throw 'not the PNG';

  @override
  Future<Transcoded> crateApiCodecTranscode({
    required List<int> bytes,
    required CodecFormat format,
    required int quality,
    required int maxEdge,
    required bool keepMetadata,
    required int bitDepth,
  }) async => Transcoded(bytes: png, hdr: HdrOutcome.none, dropped: const []);

  /// Joined colour and alpha grids (IMG-19) end in [joinedMark]; [joinFails]
  /// stands for grids DarkLib refuses.
  static const joinedMark = 0xA1;
  final joins = <(int, int)>[];
  bool joinFails = false;

  @override
  Future<Uint8List> crateApiCodecHeifJoinAlpha({
    required List<int> colour,
    required List<int> alpha,
  }) async {
    joins.add((colour.length, alpha.length));
    if (joinFails) throw 'heif alpha join: grids differ';
    return Uint8List.fromList([...colour, joinedMark]);
  }

  /// Only a joined HEIC declares an alpha plane; any other output lost it.
  @override
  Future<AlphaKept> crateApiVerifyAlphaKept({
    required List<int> source,
    required List<int> output,
  }) async => output.last == joinedMark
      ? AlphaKept.declared
      : bakeKeepsAlpha
      ? AlphaKept.kept
      : AlphaKept.lost;
  bool bakeKeepsAlpha = false;

  @override
  Future<Transplanted> crateApiMetadataTransplantMetadata({
    required List<int> source,
    required List<int> target,
  }) async {
    metadataCalls.add('transplant');
    return Transplanted(bytes: Uint8List.fromList(target), dropped: dropped);
  }

  @override
  Future<Uint8List> crateApiMetadataStripMetadata({
    required List<int> bytes,
    required bool stripIcc,
  }) async {
    metadataCalls.add(stripIcc ? 'strip+icc' : 'strip');
    return Uint8List.fromList(bytes);
  }
}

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
    return encodedHeader(DefaultFormat.heic);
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
  final source = encodedHeader(DefaultFormat.jpeg);
  late _Plugin plugin;
  late List<Map> tileCalls;
  late List<Map> jpegCalls;
  late bool tilesFail;
  // As the S25 Edge does with one wider or taller than 4096 (IMG-91).
  late bool refusesAvif;
  late bool tenBit;

  setUp(() {
    NativeImageEncoder.onAndroid = true;
    api.metadataCalls.clear();
    api.reencodeQualities.clear();
    api.reencodeError = null;
    api.joins.clear();
    api.joinFails = false;
    tileCalls = [];
    tilesFail = false;
    refusesAvif = false;
    api.resizes.clear();
    tenBit = true;
    NativeImageEncoder.resetHeicTenBit();
    final old = FlutterImageCompressPlatform.instance;
    plugin = _Plugin();
    FlutterImageCompressPlatform.instance = plugin;
    addTearDown(() => FlutterImageCompressPlatform.instance = old);
    jpegCalls = [];
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'heicTenBit') return tenBit;
      final bytes = (call.arguments as Map?)?['bytes'];
      final refused =
          refusesAvif &&
          bytes is Uint8List &&
          ImageProbe.sniff(bytes) == SniffedFormat.avif;
      final dir = await Directory.systemTemp.createTemp('hayn-route-test');
      if (call.method == 'bakeUprightFile') {
        jpegCalls.add(call.arguments as Map);
        if (tilesFail || refused) return null;
        final file = File('${dir.path}/out.jpg');
        await file.writeAsBytes(encodedHeader(DefaultFormat.jpeg));
        return file.path;
      }
      if (call.method != 'encodeHeicTiles') return null;
      tileCalls.add(call.arguments as Map);
      if (tilesFail || refused) return null;
      final file = File('${dir.path}/out.heic');
      await file.writeAsBytes(encodedHeader(DefaultFormat.heic));
      final alpha = File('${dir.path}/alpha.heic');
      if ((call.arguments as Map)['alpha'] == true) {
        await alpha.writeAsBytes(encodedHeader(DefaultFormat.heic));
      }
      return {
        'path': file.path,
        'codec': 'test.hevc',
        'rateMode': 'qp',
        if (alpha.existsSync()) 'alphaPath': alpha.path,
      };
    });
  });
  tearDown(() {
    NativeImageEncoder.onAndroid = false;
    messenger.setMockMethodCallHandler(channel, null);
  });

  Future<EncodedImage> heic(SourceFacts facts, {bool keepMetadata = false}) =>
      ImageEncoder.encode(
        source: source,
        target: DefaultFormat.heic,
        quality: 85,
        facts: facts,
        keepMetadata: keepMetadata,
      );

  const opaque = SourceFacts(
    alpha: false,
    directHdr: false,
    gainMap: false,
    width: 16128,
    height: 12096,
    orientation: 6,
  );

  test(
    'an opaque source takes the tiles, its orientation and quality',
    () async {
      final r = await heic(opaque);
      expect(r.backend, MediaBackend.androidHeic);
      expect(r.format, DefaultFormat.heic);
      expect(tileCalls.single['orientation'], 6);
      expect(tileCalls.single['quality'], 85);
      expect(plugin.calls, isEmpty);
      // Without metadata the profile still travels (IMG-08).
      expect(api.metadataCalls, ['transplant', 'strip']);
      expect(r.diagnostics, isEmpty);
    },
  );

  test('with metadata the source\'s is carried whole', () async {
    await heic(opaque, keepMetadata: true);
    expect(api.metadataCalls, ['transplant']);
  });

  // RV-04: a kind the output's container cannot take is recorded, not
  // dropped unsaid; the rest is carried.
  test('what the output could not take is in the diagnosis', () async {
    api.dropped = const [MetaKind.iptc];
    addTearDown(() => api.dropped = const []);
    final r = await heic(opaque, keepMetadata: true);
    expect(r.backend, MediaBackend.androidHeic);
    expect(
      r.diagnostics.map((d) => d.code),
      contains(MediaDiagnosticCode.metadataDropped),
    );
  });

  test('a 12 MP source takes the tiles too, with its profile', () async {
    for (final keepMetadata in [false, true]) {
      api.metadataCalls.clear();
      final r = await heic(
        const SourceFacts(
          alpha: false,
          directHdr: false,
          gainMap: false,
          width: 4032,
          height: 3024,
        ),
        keepMetadata: keepMetadata,
      );
      expect(r.backend, MediaBackend.androidHeic);
      expect(
        api.metadataCalls,
        keepMetadata ? ['transplant'] : ['transplant', 'strip'],
      );
    }
    expect(tileCalls, hasLength(2));
    expect(plugin.calls, isEmpty);
  });

  // IMG-19: a source that is or may be transparent gets the alpha grid too,
  // joined by DarkLib; an opaque one does not.
  test('alpha and unknown alpha take the tiles with the alpha grid', () async {
    await heic(opaque);
    expect(tileCalls.single['alpha'], isNull);
    expect(api.joins, isEmpty);

    final known = await heic(
      const SourceFacts(alpha: true, directHdr: false, gainMap: false),
    );
    expect(tileCalls.last['alpha'], isTrue);
    expect(known.backend, MediaBackend.androidHeic);
    expect(known.bytes.last, _Api.joinedMark);

    await heic(
      const SourceFacts(alpha: null, directHdr: false, gainMap: false),
    );
    expect(tileCalls.last['alpha'], isTrue);
    expect(api.joins, hasLength(2));
    expect(plugin.calls, isEmpty);

    NativeImageEncoder.onAndroid = false;
    await heic(opaque);
    expect(tileCalls, hasLength(3));
    expect(plugin.calls, [CompressFormat.heic], reason: 'iOS fallback only');
  });

  // Android's HEIF decoder drops a HEIC's alpha (IMG-15): a transparent HEIC
  // goes in as the bridge's upright decode, with no orientation again.
  test('a transparent HEIC source goes in through the bridge', () async {
    api.bakeKeepsAlpha = true;
    addTearDown(() => api.bakeKeepsAlpha = false);
    await ImageEncoder.encode(
      source: encodedHeader(DefaultFormat.heic),
      target: DefaultFormat.heic,
      quality: 85,
      facts: const SourceFacts(
        alpha: true,
        directHdr: false,
        gainMap: false,
        orientation: 6,
      ),
      keepMetadata: true,
    );
    expect(jpegCalls, hasLength(1), reason: 'bakeUprightFile');
    expect(tileCalls.single['orientation'], 0);
    expect(tileCalls.single['alpha'], isTrue);
  });

  // The output is a HEIC DarkLib cannot decode, so nothing later would tell.
  for (final source in [DefaultFormat.heic, DefaultFormat.avif]) {
    test(
      'a ${source.name} whose alpha was not read is no opaque HEIC',
      () async {
        await expectLater(
          ImageEncoder.encode(
            source: encodedHeader(source),
            target: DefaultFormat.heic,
            quality: 85,
            facts: const SourceFacts(
              alpha: true,
              directHdr: false,
              gainMap: false,
            ),
            keepMetadata: true,
          ),
          throwsA(isA<ImageEncodingFailure>()),
        );
        expect(tileCalls, isEmpty);
      },
    );
  }

  test('a join DarkLib refuses fails the HEIC: no other encoder', () async {
    api.joinFails = true;
    final failure = await heic(
      const SourceFacts(alpha: true, directHdr: false, gainMap: false),
    ).then<Object?>((_) => null, onError: (Object e) => e);
    expect(failure, isA<ImageEncodingFailure>());
    expect(plugin.calls, isEmpty);
    expect(
      (failure! as ImageEncodingFailure).diagnostics.map((d) => d.toString()),
      contains('androidHeic.encode.emptyOutput'),
    );
  });

  // The alpha grid is 8 bits: a transparent source asked for 10 gets 8,
  // recorded as for a phone without Main10.
  test('a transparent HEIC is 8 bits', () async {
    final r = await ImageEncoder.encode(
      source: source,
      target: DefaultFormat.heic,
      quality: 85,
      facts: const SourceFacts(alpha: true, directHdr: false, gainMap: false),
      keepMetadata: false,
      bitDepth: 10,
    );
    expect(tileCalls.single['depth'], 8);
    expect(
      r.diagnostics.map((d) => d.toString()),
      contains('androidHeic.encode.depthReduced'),
    );
  });

  test('when the tiles fail, it fails: the plugin is never asked', () async {
    tilesFail = true;
    final failure = await heic(
      opaque,
    ).then<Object?>((_) => null, onError: (Object e) => e);
    expect(failure, isA<ImageEncodingFailure>());
    expect(tileCalls, hasLength(1));
    expect(plugin.calls, isEmpty);
    expect(
      (failure! as ImageEncodingFailure).diagnostics.map((d) => d.toString()),
      contains('androidHeic.encode.emptyOutput'),
    );
  });

  // IMG-23: the user's 8 or 10, or the source's depth ("match"); 10 needs
  // Main10, and a device without it writes 8, recorded.
  test('HEIC depth: the choice, else the source\'s', () async {
    Future<int> depthFor(int bitDepth, int? sourceDepth) async {
      tileCalls.clear();
      await ImageEncoder.encode(
        source: source,
        target: DefaultFormat.heic,
        quality: 85,
        facts: SourceFacts(
          alpha: false,
          directHdr: false,
          gainMap: false,
          bitDepth: sourceDepth,
        ),
        keepMetadata: false,
        bitDepth: bitDepth,
      );
      return tileCalls.single['depth'] as int;
    }

    expect(await depthFor(10, 8), 10);
    expect(await depthFor(8, 10), 8);
    expect(await depthFor(0, 10), 10);
    expect(await depthFor(0, 8), 8);
    expect(await depthFor(0, null), 8);
  });

  // IMG-23 (M-08): the depth the user chose binds. iOS ImageIO wrote an
  // 8-bit HEIC for a 10-bit request; an output of another depth is not the
  // result, whatever engine made it.
  test('an output not at the chosen depth is not taken', () async {
    api.writtenDepth = 8;
    addTearDown(() => api.writtenDepth = null);
    ImageEncodingFailure? failure;
    try {
      await ImageEncoder.encode(
        source: source,
        target: DefaultFormat.heic,
        quality: 85,
        facts: opaque,
        keepMetadata: false,
        bitDepth: 10,
      );
    } on ImageEncodingFailure catch (e) {
      failure = e;
    }
    expect(
      failure?.diagnostics.map((d) => d.code),
      contains(MediaDiagnosticCode.depthMismatch),
    );
    // At the chosen depth, or "match", it is.
    api.writtenDepth = 10;
    expect(
      (await ImageEncoder.encode(
        source: source,
        target: DefaultFormat.heic,
        quality: 85,
        facts: opaque,
        keepMetadata: false,
        bitDepth: 10,
      )).backend,
      MediaBackend.androidHeic,
    );
  });

  test('HEIC depth: no Main10 writes 8, recorded', () async {
    tenBit = false;
    final r = await ImageEncoder.encode(
      source: source,
      target: DefaultFormat.heic,
      quality: 85,
      facts: const SourceFacts(
        alpha: false,
        directHdr: false,
        gainMap: false,
        bitDepth: 10,
      ),
      keepMetadata: false,
    );
    expect(tileCalls.single['depth'], 8);
    expect(
      r.diagnostics.map((d) => d.toString()),
      contains('androidHeic.encode.depthReduced'),
    );
  });

  const phone = SourceFacts(
    alpha: false,
    directHdr: false,
    gainMap: false,
    width: 4032,
    height: 3024,
  );

  // Any source but a JPEG takes the platform path: a PNG here.
  final png = Uint8List.fromList([0x89, 0x50, 0x4E, 0x47, 13, 10, 26, 10]);

  Future<EncodedImage> jpeg({
    bool keepMetadata = false,
    SourceFacts facts = phone,
    Uint8List? from,
  }) => ImageEncoder.encode(
    source: from ?? source,
    target: DefaultFormat.jpeg,
    quality: 85,
    facts: facts,
    keepMetadata: keepMetadata,
  );

  test(
    'JPEG from a PNG: the decoder\'s raw values, the profile carried',
    () async {
      final r = await jpeg(from: png);
      expect(r.backend, MediaBackend.androidJpeg);
      expect(r.format, DefaultFormat.jpeg);
      expect(jpegCalls.single['colours'], 'raw');
      expect(jpegCalls.single['jpegQuality'], 85);
      expect(plugin.calls, isEmpty);
      expect(api.reencodeQualities, isEmpty);
      expect(api.metadataCalls, ['transplant', 'strip']);
      api.metadataCalls.clear();
      await jpeg(from: png, keepMetadata: true);
      expect(api.metadataCalls, ['transplant']);
    },
  );

  test('JPEG: when the bridge fails, it fails without the plugin', () async {
    tilesFail = true;
    await expectLater(jpeg(from: png), throwsA(isA<ImageEncodingFailure>()));
    expect(jpegCalls, hasLength(1));
    expect(plugin.calls, isEmpty);
  });

  test('a JPEG source streams at every size, metadata as it is', () async {
    for (final facts in [phone, opaque]) {
      final r = await jpeg(facts: facts, keepMetadata: true);
      expect(r.backend, MediaBackend.darklibJpeg);
      expect(r.format, DefaultFormat.jpeg);
    }
    expect(api.reencodeQualities, [85, 85]);
    expect(jpegCalls, isEmpty, reason: 'no whole bitmap');
    // DarkLib carried the source's segments itself, orientation included.
    expect(api.metadataCalls, isEmpty);
  });

  test('a JPEG source without metadata: stripped, orientation kept', () async {
    await jpeg();
    expect(api.metadataCalls, ['strip'], reason: 'strip keeps the tag');
  });

  test('the stream declines: the platform path, admitted again', () async {
    api.reencodeError = 'unsupported:jpeg_progressive';
    final r = await jpeg(facts: opaque);
    expect(r.backend, MediaBackend.androidJpeg);
    expect(jpegCalls, hasLength(1));
    expect(
      r.diagnostics.map((d) => d.toString()),
      containsAll([
        'darklib.encode.unsupportedSource',
        'darklibJpeg.encode.formatFallback',
      ]),
    );
  });

  group('an AVIF that Android does not decode (IMG-91)', () {
    final avif = encodedHeader(DefaultFormat.avif);
    const facts = SourceFacts(
      alpha: false,
      directHdr: false,
      gainMap: false,
      width: 4608,
      height: 3456,
      bitDepth: 10,
    );
    Future<EncodedImage> encode(DefaultFormat target) => ImageEncoder.encode(
      source: avif,
      target: target,
      quality: 85,
      facts: facts,
      keepMetadata: true,
    );
    setUp(() {
      refusesAvif = true;
      const paths = MethodChannel('plugins.flutter.io/path_provider');
      final dir = Directory.systemTemp.createTempSync('hayn-route-test');
      messenger.setMockMethodCallHandler(paths, (_) async => dir.path);
      addTearDown(() {
        messenger.setMockMethodCallHandler(paths, null);
        dir.deleteSync(recursive: true);
      });
    });

    test('goes to HEIC and JPEG by DarkLib\'s pixels', () async {
      api.writtenDepth = 10;
      addTearDown(() => api.writtenDepth = null);
      final heic = await encode(DefaultFormat.heic);
      expect(heic.format, DefaultFormat.heic);
      expect(api.resizes, [(4608, 3456)]);
      expect(tileCalls, hasLength(2));
      expect(tileCalls.last['png'], endsWith('.png'));
      expect(tileCalls.last['depth'], 10);
      expect((await encode(DefaultFormat.jpeg)).format, DefaultFormat.jpeg);
      expect(jpegCalls.single['bytes'], avif);
    });

    test('is not decoded twice when Android reads it', () async {
      refusesAvif = false;
      api.writtenDepth = 10;
      addTearDown(() => api.writtenDepth = null);
      await encode(DefaultFormat.heic);
      expect(api.resizes, isEmpty);
      expect(tileCalls, hasLength(1));
    });

    test('is shown by DarkLib\'s pixels', () async {
      final shown = await NativeImageEncoder.bakeUpright(
        source: avif,
        keepMetadata: false,
        keepOriginalTime: true,
        maxEdge: 2048,
        colours: BakeColours.srgb,
      );
      expect(shown, isNotNull);
      expect(jpegCalls.map((c) => c['bytes']), [avif, _Api.png]);
    });
  });

  test('only an original JPEG streams, on Android', () {
    expect(
      ImageEncoder.jpegRoute(png, DefaultFormat.jpeg, opaque),
      JpegRoute.platform,
    );
    expect(
      ImageEncoder.jpegRoute(source, DefaultFormat.heic, opaque),
      JpegRoute.platform,
    );
    const hdr = SourceFacts(alpha: false, directHdr: true, gainMap: false);
    expect(
      ImageEncoder.jpegRoute(source, DefaultFormat.jpeg, hdr),
      JpegRoute.platform,
      reason: 'an HDR source arrives as its SDR rendition',
    );
    NativeImageEncoder.onAndroid = false;
    expect(
      ImageEncoder.jpegRoute(source, DefaultFormat.jpeg, opaque),
      JpegRoute.platform,
      reason: 'iOS keeps ImageIO until M-08 decides',
    );
  });

  test('the gate expects the stream\'s memory, not a whole bitmap', () {
    const mb = 1 << 20;
    final whole = ImageEncoder.memoryEstimate(
      opaque,
      DefaultFormat.jpeg,
      34 * mb,
    );
    final stream = ImageEncoder.memoryEstimate(
      opaque,
      DefaultFormat.jpeg,
      34 * mb,
      jpegRoute: JpegRoute.stream,
    );
    expect(whole ~/ mb, greaterThan(1700));
    expect(stream ~/ mb, inInclusiveRange(250, 400));
  });
}
