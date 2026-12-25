import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/app/l10n/app_localizations.dart';
import 'package:hayn/app/theme/app_theme.dart';
import 'package:hayn/core/storage/app_temp_cleanup.dart';
import 'package:hayn/data/index/media_index_database.dart';
import 'package:hayn/features/audio/data/native_music_remover.dart';
import 'package:hayn/features/audio/presentation/separate_audio_screen.dart';
import 'package:hayn/features/library/presentation/widgets/asset_metadata_sheet.dart';
import 'package:hayn/features/trash/data/trash_repository.dart';
import 'package:path/path.dart' as p;
import 'package:photo_manager/photo_manager.dart';

class _FakeVideoAsset extends Fake implements AssetEntity {
  _FakeVideoAsset(this.onFile);

  final VoidCallback onFile;
  @override
  String get id => 'video-1';

  @override
  AssetType get type => AssetType.video;

  @override
  int get width => 1920;

  @override
  int get height => 1080;

  @override
  int get orientatedWidth => 1920;

  @override
  int get orientatedHeight => 1080;

  @override
  Duration get videoDuration => const Duration(seconds: 8);

  @override
  double? get latitude => null;

  @override
  double? get longitude => null;

  @override
  DateTime get createDateTime => DateTime(2026, 1, 1);

  @override
  String? get title => 'clip.mp4';

  @override
  Future<String> get titleAsync async => 'clip.mp4';

  @override
  Future<File?> get file async {
    onFile();
    return null;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const sizeChannel = MethodChannel('hayn/media_size');
  const videoChannel = MethodChannel('hayn/video');

  test(
    'AppTempCleanup.sweepTempDirectory removes Hayn artifacts and keeps other caches',
    () async {
      final tempDir = await Directory.systemTemp.createTemp('hayn_sweep_test_');
      addTearDown(() async {
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      });

      const ownedFileNames = [
        'vedit_123.mp4',
        'vcomp_123.mp4',
        'noaudio_123.mp4',
        'gif_123.gif',
        'hayn-region-123',
        'darklib-region-123-0',
        'hayn-alpha-123.hevc',
        'hayn-exif-form-123',
        'hayn-heic-123.heic',
        'hayn-bake-123.jpg',
        'hayn-crop-123.png',
        'hayn_audio_123_clip.m4a',
        'hayn_clean_audio_123.wav',
        'hayn_nomusic_123.mp4',
        'hayn_fallback_pcm_123.wav',
      ];
      for (final name in ownedFileNames) {
        await File(p.join(tempDir.path, name)).writeAsBytes([1, 2, 3]);
      }

      const ownedDirs = [
        'current',
        'hayn-video-source-abc',
        'photo-animation-abc',
        'still-frame-abc',
      ];
      for (final dirName in ownedDirs) {
        final d = Directory(p.join(tempDir.path, dirName));
        await d.create(recursive: true);
        await File(p.join(d.path, 'payload.bin')).writeAsBytes([4, 5]);
      }

      final gpuCacheDir = Directory(p.join(tempDir.path, 'litert_gpu_cache'));
      await gpuCacheDir.create(recursive: true);
      final gpuCacheFile = File(p.join(gpuCacheDir.path, 'shader.bin'));
      await gpuCacheFile.writeAsBytes([9]);

      final otherDir = Directory(p.join(tempDir.path, 'other_plugin'));
      await otherDir.create(recursive: true);
      final userFile = File(p.join(tempDir.path, 'user-notes.txt'));
      await userFile.writeAsString('keep');

      final deleted = await AppTempCleanup.sweepTempDirectory(tempDir);
      expect(deleted, ownedFileNames.length + ownedDirs.length);

      for (final name in ownedFileNames) {
        expect(await File(p.join(tempDir.path, name)).exists(), isFalse);
      }
      for (final dirName in ownedDirs) {
        expect(
          await Directory(p.join(tempDir.path, dirName)).exists(),
          isFalse,
        );
      }
      expect(await gpuCacheFile.exists(), isTrue);
      expect(await otherDir.exists(), isTrue);
      expect(await userFile.exists(), isTrue);
    },
  );

  test(
    'AppTempCleanup.isHaynTempAudioFile accepts temp hayn_audio_ and rejects others',
    () async {
      final root = await Directory.systemTemp.createTemp('hayn_audio_check_');
      addTearDown(() async {
        if (await root.exists()) await root.delete(recursive: true);
      });
      final tmpDir = Directory(p.join(root.path, 'tmp'));
      final otherDir = Directory(p.join(root.path, 'other'));
      await tmpDir.create(recursive: true);
      await otherDir.create(recursive: true);

      expect(
        AppTempCleanup.isHaynTempAudioFile(
          p.join(tmpDir.path, 'hayn_audio_123_clip.m4a'),
          tmpDir,
        ),
        isTrue,
      );
      expect(
        AppTempCleanup.isHaynTempAudioFile(
          p.join(tmpDir.path, 'clip.m4a'),
          tmpDir,
        ),
        isFalse,
      );
      expect(
        AppTempCleanup.isHaynTempAudioFile(
          p.join(otherDir.path, 'hayn_audio_123_clip.m4a'),
          tmpDir,
        ),
        isFalse,
      );
    },
  );

  test(
    'TrashRepository.purgeOrphanedBackups removes unreferenced files and keeps pending/committed',
    () async {
      final db = MediaIndexDatabase(NativeDatabase.memory());
      final root = await Directory.systemTemp.createTemp('hayn_trash_purge_');
      addTearDown(() async {
        await db.close();
        if (await root.exists()) await root.delete(recursive: true);
      });

      final repo = TrashRepository(db, backupRoot: root);
      expect(await repo.purgeOrphanedBackups(), 0);

      final pendingPath = await repo.writeBackup(
        'pending-1',
        Uint8List.fromList([1, 2]),
        ext: 'jpg',
      );
      await repo.insertPending(
        TrashDraft(
          id: 'pending-1',
          originalAssetId: 'a1',
          filename: 'a1.jpg',
          backupPath: pendingPath,
        ),
      );

      final committedPath = await repo.writeBackup(
        'committed-1',
        Uint8List.fromList([3, 4]),
        ext: 'jpg',
      );
      await repo.insertPending(
        TrashDraft(
          id: 'committed-1',
          originalAssetId: 'a2',
          filename: 'a2.jpg',
          backupPath:
              '/old-container-uuid/Library/Application Support/hayn_trash/committed-1.jpg',
        ),
      );
      await repo.markCommitted('committed-1', newAssetId: 'a2');

      final orphanPath = p.join(root.path, 'hayn_trash', 'orphan-999.jpg');
      await File(orphanPath).writeAsBytes([7, 8, 9]);

      final removed = await repo.purgeOrphanedBackups();
      expect(removed, 1);
      expect(await File(pendingPath).exists(), isTrue);
      expect(await File(committedPath).exists(), isTrue);
      expect(await File(orphanPath).exists(), isFalse);
    },
  );

  testWidgets(
    'AssetMetadataSheet reads video size via MediaSizeChannel without calling asset.file',
    (tester) async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(sizeChannel, (call) async {
            if (call.method == 'getSizes') {
              return <String, Object?>{'video-1': 10 * 1024 * 1024};
            }
            return null;
          });
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(videoChannel, (_) async => null);
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(sizeChannel, null);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(videoChannel, null);
      });

      var fileCalls = 0;
      final asset = _FakeVideoAsset(() => fileCalls++);
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: AppTheme.light,
            locale: const Locale('en'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(body: AssetMetadataSheet(asset: asset)),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(fileCalls, 0);
      expect(find.textContaining('10.0 MB'), findsOneWidget);
    },
  );

  testWidgets(
    'SeparateAudioScreen deletes temp hayn_audio_ copy on dispose and preserves non-temp audio',
    (tester) async {
      late Directory root;
      late Directory tmpDir;
      late File copiedAudio;
      late File userAudio;
      await tester.runAsync(() async {
        root = await Directory.systemTemp.createTemp('hayn_audio_dispose_');
        tmpDir = Directory(p.join(root.path, 'tmp'));
        final keepDir = Directory(p.join(root.path, 'user'));
        await tmpDir.create(recursive: true);
        await keepDir.create(recursive: true);
        copiedAudio = File(p.join(tmpDir.path, 'hayn_audio_42_song.m4a'));
        userAudio = File(p.join(keepDir.path, 'song.m4a'));
        await copiedAudio.writeAsBytes([1, 2, 3]);
        await userAudio.writeAsBytes([4, 5, 6]);
      });

      AppTempCleanup.setTempDirProviderForTest(() async => tmpDir);
      addTearDown(() {
        AppTempCleanup.setTempDirProviderForTest(null);
        if (root.existsSync()) root.deleteSync(recursive: true);
      });

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: AppTheme.light,
            locale: const Locale('en'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: SeparateAudioScreen(
              key: const ValueKey('copied-audio'),
              audioFile: PickedAudioFile(
                path: copiedAudio.path,
                name: 'song.m4a',
              ),
            ),
          ),
        ),
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: AppTheme.light,
            locale: const Locale('en'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: SeparateAudioScreen(
              key: const ValueKey('user-audio'),
              audioFile: PickedAudioFile(
                path: userAudio.path,
                name: 'song.m4a',
              ),
            ),
          ),
        ),
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );

      expect(copiedAudio.existsSync(), isFalse);
      expect(userAudio.existsSync(), isTrue);
    },
  );

  // V4: the normalize folder of a compress was not Hayn's to the sweep, so
  // one left by a killed process stayed for good.
  test(
    'a left normalize folder goes; a live one, a look-alike and a link stay',
    () async {
      final tempDir = await Directory.systemTemp.createTemp('v4-sweep-');
      addTearDown(() => tempDir.delete(recursive: true));
      final left = Directory(p.join(tempDir.path, 'hayn-video-normalize-a1'));
      await left.create();
      await File(
        p.join(left.path, 'source.mp4'),
      ).writeAsBytes([1, 2]); // partial
      final lookAlike = Directory(
        p.join(tempDir.path, 'xhayn-video-normalize-'),
      );
      await lookAlike.create();
      final target = Directory(p.join(tempDir.path, 'kept-target'));
      await target.create();
      final link = Link(p.join(tempDir.path, 'hayn-video-normalize-link'));
      await link.create(target.path);
      final sweepStart = DateTime.now();
      // Made by a compress that started once the sweep had begun.
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final live = Directory(p.join(tempDir.path, 'hayn-video-normalize-live'));
      await live.create();

      for (var run = 0; run < 2; run++) {
        await AppTempCleanup.sweepTempDirectory(tempDir, since: sweepStart);
        expect(await left.exists(), isFalse);
        expect(await live.exists(), isTrue, reason: 'run $run');
        expect(await lookAlike.exists(), isTrue);
        expect(await link.exists(), isTrue);
        expect(await target.exists(), isTrue);
      }
    },
  );

  test(
    'the iOS launch sweep reaches tmp and the picker\'s Inbox (AUD-19)',
    () async {
      final root = Directory.systemTemp.createTempSync('hayn_ios_tmp_');
      addTearDown(() => root.deleteSync(recursive: true));
      File file(String path) =>
          File('${root.path}/$path')..createSync(recursive: true);
      final caches = file('Caches/hayn_audio_1_a.m4a');
      final picked = file('tmp/hayn_audio_1_a.m4a');
      final inbox = file('tmp/app.naqaa.hayn-Inbox/a.m4a');
      final video = file('tmp/hayn-video-source-1/source.mov');
      final other = file('tmp/other/keep.bin');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await IOOverrides.runZoned(
        () => AppTempCleanup.sweepOnLaunch(
          tempDirProvider: () async => caches.parent,
          clearPhotoManagerCache: () async {},
          ios: true,
        ),
        getSystemTempDirectory: () => picked.parent,
      );
      for (final gone in [caches, picked, inbox, video]) {
        expect(gone.existsSync(), isFalse, reason: gone.path);
      }
      expect(other.existsSync(), isTrue);
    },
  );

  test(
    'iOS drops the read photos, not a running task\'s video (AUD-20)',
    () async {
      final tmp = Directory.systemTemp.createTempSync('hayn_pm_');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final photo = File('${tmp.path}/.image/a.jpg')
        ..createSync(recursive: true);
      final video = File('${tmp.path}/.video/a.mp4')
        ..createSync(recursive: true);
      await IOOverrides.runZoned(
        () => AppTempCleanup.clearPhotoManagerFiles(android: false),
        getSystemTempDirectory: () => tmp,
      );
      expect(photo.existsSync(), isFalse);
      expect(video.existsSync(), isTrue);
    },
  );

  test(
    'Android keeps the thumbnails, drops the exported photos (AUD-04)',
    () async {
      final dir = Directory.systemTemp.createTempSync('hayn_pm_');
      addTearDown(() {
        AppTempCleanup.setTempDirProviderForTest(null);
        dir.deleteSync(recursive: true);
      });
      AppTempCleanup.setTempDirProviderForTest(() async => dir);
      final exported = File('${dir.path}/pm_12_o_IMG.jpg')..createSync();
      final thumb = File('${dir.path}/image_manager_disk_cache/a.0')
        ..createSync(recursive: true);
      await AppTempCleanup.clearPhotoManagerFiles(android: true);
      expect(exported.existsSync(), isFalse);
      expect(thumb.existsSync(), isTrue);
    },
  );
}
