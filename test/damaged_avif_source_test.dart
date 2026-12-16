import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/core/capabilities/format_capabilities.dart';
import 'package:hayn/core/darklib/darklib.dart';
import 'package:hayn/core/diagnostics/media_diagnostics.dart';
import 'package:hayn/features/image_ops/data/image_crop_task.dart';
import 'package:hayn/features/image_ops/data/image_encoder.dart';
import 'package:hayn/features/image_ops/data/image_probe.dart';
import 'package:hayn/features/image_ops/data/native_image_encoder.dart';
import 'package:hayn/features/image_ops/data/source_facts.dart';
import 'package:hayn/features/settings/providers/preferences_providers.dart';
import 'package:hayn/src/rust/frb_generated.dart';

import 'support/encoded_headers.dart';

// IMG-55: ImageIO answers a damaged AVIF with a black picture and no error, so
// the compress screen offered a black image in place of the original.

class _Api extends Fake implements DarkLibApi {
  bool damaged = false;
  int asked = 0;

  @override
  Future<bool> crateApiVerifyAvifDamaged({required List<int> bytes}) async {
    asked++;
    return damaged;
  }

  @override
  Future<Transcoded> crateApiCodecTranscode({
    required List<int> bytes,
    required DarkLibFormat format,
    required int quality,
    required int maxEdge,
    required bool keepMetadata,
    required int bitDepth,
  }) => Future<Transcoded>.error('malformed image: avif decode failed');

  @override
  Future<Facts> crateApiInspectInspectImage({required List<int> bytes}) async =>
      const Facts(
        transfer: Transfer.noHdrSignal,
        gainMap: Presence.absent,
        alpha: Presence.absent,
        width: 100,
        height: 100,
        orientation: 0,
        bitDepth: 8,
      );
}

Uint8List _avif() =>
    Uint8List.fromList([0, 0, 0, 20, ...'ftypavif0000mif1'.codeUnits]);

const _facts = SourceFacts(
  alpha: false,
  directHdr: false,
  gainMap: false,
  width: 100,
  height: 100,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const plugin = MethodChannel('flutter_image_compress');
  final api = _Api();
  final calls = <String>[];

  setUpAll(() => DarkLib.initMock(api: api));
  setUp(() {
    api
      ..damaged = true
      ..asked = 0;
    calls.clear();
    final android = NativeImageEncoder.onAndroid;
    NativeImageEncoder.onAndroid = false;
    addTearDown(() => NativeImageEncoder.onAndroid = android);
    // ImageIO "succeeds" with an image of the asked format, and so does the
    // plugin behind it.
    messenger.setMockMethodCallHandler(NativeImageEncoder.channel, (call) {
      // Neither decodes the picture.
      if (call.method == 'memoryInfo' || call.method == 'probeImage') {
        return null;
      }
      calls.add(call.method);
      return Future.value(encodedHeader(DefaultFormat.heic));
    });
    messenger.setMockMethodCallHandler(plugin, (call) {
      if (call.method.startsWith('compress')) calls.add(call.method);
      return Future.value(encodedHeader(DefaultFormat.heic));
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(NativeImageEncoder.channel, null);
      messenger.setMockMethodCallHandler(plugin, null);
    });
  });

  Future<EncodedImage> encode(Uint8List source, {bool fallback = false}) =>
      ImageEncoder.encode(
        source: source,
        target: DefaultFormat.heic,
        quality: 80,
        facts: _facts,
        keepMetadata: false,
        allowFormatFallback: fallback,
      );

  for (final fallback in [false, true]) {
    test('a damaged AVIF is refused before ImageIO (fallback $fallback)', () {
      return expectLater(
        encode(_avif(), fallback: fallback),
        throwsA(
          isA<ImageEncodingFailure>().having(
            (f) => f.diagnostics.map((e) => e.code),
            'codes',
            contains(MediaDiagnosticCode.damagedSource),
          ),
        ),
      ).then((_) => expect(calls, isEmpty));
    });
  }

  test('a sound AVIF still goes to ImageIO, decoded once per image', () async {
    api.damaged = false;
    final source = _avif();
    expect((await encode(source)).format, DefaultFormat.heic);
    await encode(source);
    expect(calls, ['encodeImage', 'encodeImage']);
    expect(api.asked, 1);
  });

  test('the upright decode and the crop refuse it too', () async {
    expect(
      await NativeImageEncoder.bakeUpright(
        source: _avif(),
        keepMetadata: false,
        keepOriginalTime: true,
      ),
      isNull,
    );
    await expectLater(
      ImageCropTask.crop(
        _avif(),
        rotationQuarters: 0,
        flipH: false,
        flipV: false,
        cropFraction: const Rect.fromLTRB(0, 0, .5, .5),
        format: DefaultFormat.heic,
        quality: 80,
        caps: const FormatCapabilities(
          supportsHeic: true,
          supportsHeif: true,
          supportsAvifHardware: false,
          supportsWebp: true,
        ),
      ),
      throwsStateError,
    );
    expect(calls, isEmpty);
  });

  test('other formats are not asked about', () async {
    final jpeg = encodedHeader(DefaultFormat.jpeg);
    expect(await NativeImageEncoder.refusesDamaged(jpeg), isFalse);
    expect(api.asked, 0);
  });

  test('the estimate covers the whole decode the check makes', () {
    expect(
      ImageEncoder.memoryEstimate(
        _facts,
        DefaultFormat.heic,
        0,
        source: SniffedFormat.avif,
      ),
      100 * 100 * 8,
    );
  });
}
