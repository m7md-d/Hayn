import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/features/image_ops/data/gallery_saver.dart';
import 'package:hayn/features/image_ops/data/native_in_place_editor.dart';
import 'package:image/image.dart' as img;
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:photo_manager/photo_manager.dart';

// Android MediaStore defect test for `REV-17c` (`InPlaceWriter.kt`):
// restoring from a 0-byte backup file must be refused as `InPlaceStatus.damaged`
// instead of truncating the original to 0 bytes and reporting `restored`.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('hayn/metadata');

  setUpAll(() async {
    expect(Platform.isAndroid, isTrue, reason: 'Android MediaStore test');
    expect((await PhotoManager.requestPermissionExtend()).hasAccess, isTrue);
  });

  testWidgets('AUD-23: a save cut short leaves nothing in the gallery', (
    _,
  ) async {
    final name = 'hayn-test-aud23-${DateTime.now().millisecondsSinceEpoch}.mp4';
    // The row is made first, then the copy fails: the source is not there.
    final saved = await GallerySaver.saveVideo(
      File('${(await getTemporaryDirectory()).path}/missing.mp4'),
      filename: name,
    );
    expect(saved, isNull);
    final albums = await PhotoManager.getAssetPathList(onlyAll: true);
    final newest = await albums.first.getAssetListRange(start: 0, end: 50);
    expect([for (final a in newest) await a.titleAsync], isNot(contains(name)));
  });

  testWidgets(
    'REV-17c: InPlaceWriter.restore refuses a 0-byte backup as damaged',
    (_) async {
      final original = Uint8List.fromList(
        img.encodeJpg(img.Image(width: 32, height: 24), quality: 90),
      );
      final replacement = Uint8List.fromList(
        img.encodeJpg(img.Image(width: 16, height: 12), quality: 80),
      );
      final asset = await GallerySaver.saveImage(
        original,
        filename:
            'hayn-test-rev17c-${DateTime.now().millisecondsSinceEpoch}.jpg',
      );
      expect(asset, isNotNull);

      final tmpDir = await getTemporaryDirectory();
      final emptyBackup = File('${tmpDir.path}/hayn_empty_backup_rev17c.jpg')
        ..writeAsBytesSync(const []);
      addTearDown(() async {
        if (await emptyBackup.exists()) await emptyBackup.delete();
      });

      await channel.invokeMethod('debugInjectInPlaceFailure', {
        'mode': 'write',
      });
      final res = await NativeInPlaceEditor.editInPlace(
        assetId: asset!.id,
        bytes: replacement,
        format: 'jpeg',
        backupPath: emptyBackup.path,
      );
      final afterBytes = await (await AssetEntity.fromId(
        asset.id,
      ))?.originBytes;

      expect(
        res.status,
        InPlaceStatus.damaged,
        reason:
            '0-byte backup must be refused as damaged instead of overwriting original to 0 bytes and reporting restored (actual bytes=${afterBytes?.length})',
      );
      expect(afterBytes?.length ?? 0, greaterThan(0));
    },
  );
}
