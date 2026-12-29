import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/core/darklib/darklib.dart';
import 'package:hayn/features/image_ops/data/current_asset_bytes.dart';
import 'package:hayn/features/image_ops/data/image_crop_task.dart';
import 'package:hayn/src/rust/engine/inspect.dart';
import 'package:hayn/src/rust/frb_generated.dart';
import 'package:image/image.dart' as img;

class _Api extends Fake implements DarkLibApi {
  bool motion = false;
  late Facts facts;

  @override
  Future<bool> crateApiMetadataHasMotionVideo({
    required List<int> bytes,
  }) async => motion;

  @override
  Future<Facts> crateApiInspectInspectImage({required List<int> bytes}) async =>
      facts;
}

Uint8List _gif(int frames) {
  final first = img.Image(width: 4, height: 4);
  for (var i = 1; i < frames; i++) {
    final next = first.addFrame(img.Image(width: 4, height: 4));
    img.fill(next, color: img.ColorRgb8(200, i * 40, 0));
  }
  return img.encodeGif(first);
}

// AUD-09/10: on Android a crop in place wrote one still over an animation, or
// over a Motion Photo and its video.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final api = _Api();
  setUpAll(() async {
    DarkLib.initMock(api: api);
    await DarkLibCore.ensureReady();
  });

  test('a crop loses an animation or a Motion Photo\'s video', () async {
    api.motion = false;
    expect(await ImageCropTask.losesMotion(_gif(3)), isTrue);
    expect(await ImageCropTask.losesMotion(_gif(1)), isFalse);
    final jpeg = img.encodeJpg(img.Image(width: 4, height: 4));
    expect(await ImageCropTask.losesMotion(jpeg), isFalse);
    api.motion = true;
    expect(await ImageCropTask.losesMotion(jpeg), isTrue);
  });

  // AUD-11: an iPhone that keeps its originals in iCloud can hand over a
  // small copy of one.
  test('a small rendition of a photo is told from the photo', () async {
    Future<bool> reduced(int w, int h) {
      api.facts = Facts(
        transfer: Transfer.noHdrSignal,
        gainMap: Presence.absent,
        alpha: Presence.absent,
        width: w,
        height: h,
        orientation: 1,
        bitDepth: 8,
      );
      return CurrentAssetBytes.isReduced(Uint8List(1), 4032, 3024);
    }

    expect(await reduced(1024, 768), isTrue);
    expect(await reduced(4032, 3024), isFalse);
    expect(await reduced(3024, 4032), isFalse, reason: 'stored on its side');
    expect(await reduced(4030, 3022), isFalse, reason: 'rounded');
    expect(await reduced(0, 0), isFalse, reason: 'unknown');
  });
}
