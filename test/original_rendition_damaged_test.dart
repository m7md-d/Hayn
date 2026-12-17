import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/core/darklib/darklib.dart';
import 'package:hayn/features/image_ops/data/native_image_encoder.dart';
import 'package:hayn/features/image_ops/data/original_rendition.dart';
import 'package:hayn/src/rust/frb_generated.dart';

// IMG-55: on iOS a damaged AVIF reaches the crop screen as it is, and ImageIO
// paints it black without an error; the screen must say it cannot show it.

class _Api extends Fake implements DarkLibApi {
  bool damaged = false;

  @override
  Future<bool> crateApiVerifyAvifDamaged({required List<int> bytes}) async =>
      damaged;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final api = _Api();
  setUpAll(() async {
    DarkLib.initMock(api: api);
    await DarkLibCore.ensureReady();
  });
  setUp(() {
    final android = NativeImageEncoder.onAndroid;
    NativeImageEncoder.onAndroid = false;
    addTearDown(() => NativeImageEncoder.onAndroid = android);
  });

  // No region reader here: the rendition falls to the original itself.
  Uint8List avif() =>
      Uint8List.fromList([0, 0, 0, 20, ...'ftypavif0000mif1'.codeUnits]);

  test('a damaged AVIF gives no rendition', () async {
    api.damaged = true;
    expect(await OriginalRendition.png(avif(), maxEdge: 2048), isNull);
  });

  test('a sound one is handed to the platform as it is', () async {
    api.damaged = false;
    final source = avif();
    expect(await OriginalRendition.png(source, maxEdge: 2048), source);
  });
}
