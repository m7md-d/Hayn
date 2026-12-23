import 'package:flutter/services.dart';
import 'support/encoded_headers.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/core/diagnostics/media_diagnostics.dart';
import 'package:hayn/core/darklib/darklib.dart';
import 'package:hayn/src/rust/frb_generated.dart';
import 'package:hayn/features/image_ops/data/image_encoder.dart';
import 'package:hayn/features/image_ops/data/source_facts.dart';
import 'package:hayn/features/image_ops/data/native_avif_encoder.dart';
import 'package:hayn/features/settings/providers/preferences_providers.dart';

class _Api extends Fake implements DarkLibApi {
  int calls = 0;
  int? lastBitDepth;
  DarkLibFormat? lastFormat;
  bool empty = false;
  bool reject = false;
  bool veto = false;
  @override
  Future<Transcoded> crateApiCodecTranscode({
    required List<int> bytes,
    required DarkLibFormat format,
    required int quality,
    required int maxEdge,
    required bool keepMetadata,
    required int bitDepth,
  }) async {
    calls++;
    lastBitDepth = bitDepth;
    lastFormat = format;
    if (veto) {
      return Future<Transcoded>.error(
        'preservation_required:hdr_transfer_unsupported',
      );
    }
    if (reject) throw StateError('secret filename');
    return Transcoded(
      bytes: empty
          ? Uint8List(0)
          : encodedHeader(
              format == DarkLibFormat.webp
                  ? DefaultFormat.webp
                  : DefaultFormat.avif,
            ),
      hdr: HdrOutcome.none,
      dropped: const [],
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final api = _Api();
  setUpAll(() => DarkLib.initMock(api: api));
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const imageChannel = MethodChannel('hayn/metadata');
  const avifChannel = MethodChannel('hayn/avif');
  tearDown(() {
    messenger.setMockMethodCallHandler(imageChannel, null);
    messenger.setMockMethodCallHandler(avifChannel, null);
    api.empty = false;
    api.reject = false;
    api.veto = false;
  });

  test('primary DarkLib succeeds without touching plugin fallback', () async {
    final before = api.calls;
    final result = await ImageEncoder.encode(
      source: Uint8List(3),
      target: DefaultFormat.webp,
      quality: 80,
      facts: const SourceFacts.sdr(alpha: false),
      keepMetadata: false,
    );
    expect(api.calls, before + 1);
    expect(result.backend, MediaBackend.darklib);
    expect(result.format, DefaultFormat.webp);
    expect(result.requestedFormat, DefaultFormat.webp);
    expect(result.diagnostics, isEmpty);
  });

  test(
    'DarkLib empty and exceptional outputs have distinct diagnostics',
    () async {
      api.empty = true;
      expect(
        await DarkLibCore.transcode(
          Uint8List(3),
          format: DarkLibFormat.webp,
          quality: 80,
          keepMetadata: false,
        ),
        isNull,
      );
      expect(
        MediaDiagnostics.recent.last.code,
        MediaDiagnosticCode.emptyOutput,
      );
      api.reject = true;
      expect(
        await DarkLibCore.transcode(
          Uint8List(3),
          format: DarkLibFormat.webp,
          quality: 80,
          keepMetadata: false,
        ),
        isNull,
      );
      expect(MediaDiagnostics.recent.last.code, MediaDiagnosticCode.exception);
      expect(
        MediaDiagnostics.recent.join(),
        isNot(contains('secret filename')),
      );
    },
  );

  test(
    'primary ImageIO returns backend without attempting another format',
    () async {
      messenger.setMockMethodCallHandler(imageChannel, (call) async {
        expect(call.method, 'encodeImage');
        return encodedHeader(DefaultFormat.jpeg);
      });
      final result = await ImageEncoder.encode(
        source: Uint8List(3),
        target: DefaultFormat.jpeg,
        quality: 80,
        facts: const SourceFacts.sdr(alpha: false),
        keepMetadata: false,
      );
      expect(result.backend, MediaBackend.imageIO);
      expect(result.diagnostics, isEmpty);
    },
  );

  test(
    'transient hardware probe failure is diagnosable and retryable',
    () async {
      var probes = 0;
      messenger.setMockMethodCallHandler(avifChannel, (call) async {
        if (call.method == 'isAvailable') {
          probes++;
          if (probes == 1) throw PlatformException(code: 'transient');
          return true;
        }
        return encodedHeader(DefaultFormat.avif);
      });
      expect(await NativeAvifEncoder.isAvailable(), isFalse);
      expect(MediaDiagnostics.recent.last.operation, MediaOperation.probe);
      expect(await NativeAvifEncoder.isAvailable(), isTrue);
      expect(probes, 2);
      final result = await ImageEncoder.encode(
        source: Uint8List(3),
        target: DefaultFormat.avif,
        quality: 80,
        facts: const SourceFacts.sdr(alpha: false),
        keepMetadata: false,
      );
      expect(result.backend, MediaBackend.androidAvif);
    },
  );
  // IMG-23: AVIF stays 10-bit by default and the user picks 8 or 10. The
  // choice reaches DarkLib; the hardware encoder takes 8-bit YUV, so a 10-bit
  // choice goes to DarkLib even where the hardware is there.
  test('the chosen AVIF depth reaches the engine that can honour it', () async {
    messenger.setMockMethodCallHandler(avifChannel, (call) async {
      if (call.method == 'isAvailable') return true;
      return encodedHeader(DefaultFormat.avif);
    });
    expect(await NativeAvifEncoder.isAvailable(), isTrue);
    Future<EncodedImage> avif(int bitDepth) => ImageEncoder.encode(
      source: Uint8List(3),
      target: DefaultFormat.avif,
      quality: 80,
      facts: const SourceFacts.sdr(alpha: false),
      keepMetadata: false,
      bitDepth: bitDepth,
    );
    for (final depth in [0, 8]) {
      expect((await avif(depth)).backend, MediaBackend.androidAvif);
    }
    final ten = await avif(10);
    expect(ten.backend, MediaBackend.darklib);
    expect(api.lastBitDepth, 10);
  });

  test(
    'the still AVIF level picks the preset, and only for AVIF (IMG-74)',
    () async {
      addTearDown(() => DarkLibCore.stillAvif = 1);
      Future<DarkLibFormat?> sent(DefaultFormat target) async {
        await ImageEncoder.encode(
          source: Uint8List(3),
          target: target,
          quality: 80,
          facts: const SourceFacts.sdr(alpha: false),
          keepMetadata: false,
          bitDepth: 10,
        );
        return api.lastFormat;
      }

      for (final (level, format) in [
        (0, DarkLibFormat.avifFastest),
        (1, DarkLibFormat.avif),
        (2, DarkLibFormat.avifStrongest),
      ]) {
        DarkLibCore.stillAvif = level;
        expect(await sent(DefaultFormat.avif), format);
        expect(await sent(DefaultFormat.webp), DarkLibFormat.webp);
      }
    },
  );

  test(
    'Rust preservation veto is terminal even with permitted format recovery',
    () async {
      api.veto = true;
      var nativeCalls = 0;
      messenger.setMockMethodCallHandler(imageChannel, (call) async {
        if (call.method == 'memoryInfo') return null; // the gate's query
        nativeCalls++;
        return encodedHeader(DefaultFormat.jpeg);
      });
      await expectLater(
        ImageEncoder.encode(
          source: Uint8List(3),
          target: DefaultFormat.webp,
          quality: 80,
          facts: const SourceFacts.sdr(alpha: false),
          keepMetadata: false,
          allowFormatFallback: true,
        ),
        throwsA(
          isA<ImageEncodingFailure>().having(
            (e) => e.diagnostics.map((d) => d.code),
            'terminal diagnosis',
            contains(MediaDiagnosticCode.preservationRejected),
          ),
        ),
      );
      expect(nativeCalls, 0);
    },
  );
}
