import 'dart:io';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:video_player/video_player.dart';
import 'package:hayn/core/darklib/darklib.dart';
import 'package:hayn/core/isolates/task_progress.dart';
import 'package:hayn/features/video_ops/data/video_compress_task.dart';
import 'package:hayn/features/video_ops/data/video_failure.dart';
import 'package:hayn/features/video_ops/data/video_selection.dart';
import 'package:hayn/features/video_ops/data/video_task.dart';
import 'package:hayn/features/image_ops/data/gallery_saver.dart';
import 'package:hayn/features/video_ops/data/video_edit_task.dart';
import 'package:hayn/src/rust/api/video.dart' as rust;

// The lossless trim and rendered video crop on the phone (docs/27 §4): the real task
// on a frame-numbered video saved to the gallery, the result read back by
// the platform's own readers (Android MediaMetadataRetriever and ExoPlayer;
// iOS AVFoundation and AVPlayer). Frame n paints its halves
// (n % 16) * 12 + 22 and (n / 16) * 12 + 22. Runners:
// tool/test_android_device.sh (HAYN_EXTRA_FIXTURES=test-data/video-research)
// and tool/test_ios_device.sh. The test videos stay in the gallery.
void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('hayn/metadata');
  final artifacts = <String, String>{};

  setUpAll(() async {
    expect(await DarkLibCore.ensureReady(), isTrue);
    expect((await PhotoManager.requestPermissionExtend()).hasAccess, isTrue);
  });

  tearDownAll(() => binding.reportData = {'artifacts': artifacts});

  Future<AssetEntity> saved(String name) async {
    final File file;
    if (Platform.isIOS) {
      final docs = await getApplicationDocumentsDirectory();
      file = File('${docs.path}/video-research/$name');
    } else {
      final dir = await getTemporaryDirectory();
      file = File('${dir.path}/$name');
      await file.writeAsBytes(await _fixture('video-research/$name'));
    }
    final a = await GallerySaver.saveVideo(
      file,
      filename: 'hayn-test-vedit-$name',
      creationDate: DateTime(2026, 12, 2, 12),
    );
    return a!;
  }

  /// Frames the platform reader shows: (n, width, height, split).
  Future<List<(int, int, int, int)>> frames(String path, List<int> us) async {
    final probe = await channel.invokeMapMethod<String, Object?>(
      'debugVideoProbe',
      {'path': path, 'timesUs': us},
    );
    final list = (probe!['mmrFrames'] ?? probe['frames'])! as List;
    final re = RegExp(r'n=(-?\d+) (\d+)x(\d+) split=(-?\d+)');
    debugPrint('VEDIT probe $path $probe');
    return [
      for (final f in list)
        () {
          final m = re.firstMatch(f as String)!;
          return (
            int.parse(m[1]!),
            int.parse(m[2]!),
            int.parse(m[3]!),
            int.parse(m[4]!),
          );
        }(),
    ];
  }

  Future<(Size, Duration)> player(File f) async {
    final c = VideoPlayerController.file(f);
    try {
      await c.initialize();
      return (c.value.size, c.value.duration);
    } finally {
      await c.dispose();
    }
  }

  Future<File> run(VideoTask task) async {
    try {
      final events = await task.run().toList();
      expect(events.last, isA<TaskSucceeded>(), reason: '$events');
      final out = (await AssetEntity.fromId(task.outputAssetIds.single))!;
      return (await out.file)!;
    } finally {
      await task.cleanup();
    }
  }

  for (final name in ['x264_gop30.mp4', 'vt_hevc.mp4']) {
    testWidgets('trim $name 2.5–7.5 s: exact to the frame', (_) async {
      final src = await saved(name);
      final f = await run(
        VideoEditTask(
          assetId: src.id,
          trim: (
            start: const Duration(milliseconds: 2500),
            end: const Duration(milliseconds: 7500),
          ),
        ),
      );
      final facts = await rust.videoFacts(path: f.path);
      expect((facts.durationUs - 5000000).abs(), lessThan(2000));
      final fr = await frames(f.path, [0, 4950000]);
      expect(fr[0].$1, 75, reason: 'first frame shown is 2.5 s');
      expect(fr[1].$1, inInclusiveRange(223, 225));
      final (size, duration) = await player(f);
      debugPrint('VEDIT player $name $size $duration');
      expect((duration.inMilliseconds - 5000).abs(), lessThanOrEqualTo(40));
      expect(size, const Size(1280, 720));
      artifacts['trim-$name'] = base64Encode(await f.readAsBytes());
    });

    testWidgets('crop $name: the left quarter off', (_) async {
      final src = await saved(name);
      final task = VideoCompressTask.crop(
        assetId: src.id,
        selection: const VideoSelection(crop: Rect.fromLTRB(0.25, 0, 1, 1)),
      );
      final encoders = await VideoEncoderChannel.encoders();
      if (!encoders.avc && !encoders.hevc) {
        try {
          await expectLater(
            task.run().toList(),
            throwsA(VideoFailure.noEncoder),
          );
          expect(task.outputAssetIds, isEmpty);
          debugPrint('VEDIT crop $name: no hardware encoder; save rejected');
        } finally {
          await task.cleanup();
        }
        return;
      }
      final f = await run(task);
      final facts = await rust.videoFacts(path: f.path);
      expect((facts.width, facts.height), (960, 720));
      // Shown 960 wide, the halves' boundary moved from 640 to 320.
      final fr = await frames(f.path, [2500000]);
      expect((fr[0].$2, fr[0].$3, fr[0].$4), (960, 720, 320));
      final (size, _) = await player(f);
      debugPrint('VEDIT player crop $name $size');
      expect(size, const Size(960, 720));
    });
  }

  if (Platform.isAndroid) {
    if (const bool.fromEnvironment('HAYN_TEST_8K_CROP')) {
      testWidgets('8K crop saves a rendered 5760 × 3240 HEVC file', (_) async {
        final source = await saved('large-8k.mp4');
        final task = VideoCompressTask.crop(
          assetId: source.id,
          selection: const VideoSelection(
            crop: Rect.fromLTRB(.125, .125, .875, .875),
          ),
        );
        final output = await run(task);
        final facts = await rust.videoFacts(path: output.path);
        expect((facts.width, facts.height), (5760, 3240));
        expect(facts.codec, anyOf('hvc1', 'hev1'));
        artifacts['crop-8k.mp4'] = base64Encode(await output.readAsBytes());
      });
    }
    testWidgets('a rotated crop writes the shown size and copies AAC', (
      _,
    ) async {
      final encoders = await VideoEncoderChannel.encoders();
      if (!encoders.avc && !encoders.hevc) return;
      final source = await saved('x264_gop30_rot90.mov');
      final task = VideoCompressTask.crop(
        assetId: source.id,
        selection: const VideoSelection(crop: Rect.fromLTRB(0, .25, 1, 1)),
      );
      final output = await run(task);
      final facts = await rust.videoFacts(path: output.path);
      expect((facts.width, facts.height, facts.hasAudio), (720, 960, true));
      expect(facts.durationUs, closeTo(10000000, 40000));
      expect(task.encoderReport!['audioEncoder'], isNull);
      artifacts['crop-portrait-audio.mp4'] = base64Encode(
        await output.readAsBytes(),
      );
    });
    for (final name in ['quadrants.mp4', 'quadrants-hevc.mp4']) {
      testWidgets('renders the asymmetric rectangle from $name', (_) async {
        final encoders = await VideoEncoderChannel.encoders();
        if (!encoders.avc && !encoders.hevc) return;
        final source = await saved(name);
        final task = VideoCompressTask.crop(
          assetId: source.id,
          selection: const VideoSelection(
            crop: Rect.fromLTRB(224 / 640, 104 / 368, 544 / 640, 328 / 368),
          ),
        );
        final output = await run(task);
        final facts = await rust.videoFacts(path: output.path);
        expect((facts.width, facts.height), (320, 224));
        expect(
          await output.length(),
          lessThan(64 * 1024),
          reason: 'Local crop MP4 must not reserve 400 KB for streaming',
        );
        artifacts['rendered-$name'] = base64Encode(await output.readAsBytes());
      });
    }
  }
}

const _served = String.fromEnvironment('HAYN_FIXTURES');

Future<Uint8List> _fixture(String name) async {
  final client = HttpClient();
  try {
    final response = await (await client.getUrl(
      Uri.parse('$_served/$name'),
    )).close();
    expect(response.statusCode, HttpStatus.ok, reason: name);
    return await consolidateHttpClientResponseBytes(response);
  } finally {
    client.close();
  }
}
