import 'dart:convert';
import 'dart:io';

import 'package:ffmpeg_kit_flutter_new_min/ffprobe_kit.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/core/isolates/task_progress.dart';
import 'package:hayn/features/audio/data/music_removal_task.dart';
import 'package:hayn/features/image_ops/data/gallery_saver.dart';
import 'package:hayn/features/library/presentation/widgets/video_playback.dart';
import 'package:hayn/features/video_ops/data/ffmpeg_runner.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:photo_manager/photo_manager.dart';

// REV-28a on Android, a throwaway emulator (it saves to the gallery): an MKV
// with SRT, ASS and PGS subtitles keeps them all without its music, is saved
// as an MKV and plays. The engine is a stand-in: LiteRT ends the emulator's
// process (VID-19), and it is not what this checks.
const _pgs =
    'UEcAAEZQAAAAABYAEwFAAPAQAACAAAABAAAAAAAKAApQRwAARlAAAAAAFwAKAQAACgAKAAgA'
    'CFBHAABGUAAAAAAUAAcAAAHrgID/UEcAAEZQAAAAABUAWwAAAMAAAFQACAAIAQEBAQEBAQEA'
    'AAEBAQEBAQEBAAABAQEBAQEBAQAAAQEBAQEBAQEAAAEBAQEBAQEBAAABAQEBAQEBAQAAAQEB'
    'AQEBAQEAAAEBAQEBAQEBAABQRwAARlAAAAAAgAAAUEcAAg9YAAAAABYACwFAAPAQAAGAAAAA'
    'UEcAAg9YAAAAABcACgEAAAoACgAIAAhQRwACD1gAAAAAgAAA';

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('an MKV keeps its subtitles, is saved and plays', (_) async {
    expect((await PhotoManager.requestPermissionExtend()).hasAccess, isTrue);
    final dir = await (await getTemporaryDirectory()).createTemp('mkv-');
    Future<void> ffmpeg(List<String> args) async {
      final run = await FfmpegRunner.run(['-v', 'error', '-y', ...args]);
      expect(await run.success, isTrue, reason: args.join(' '));
    }

    Future<List<String>> streams(String path) async {
      final session = await FFprobeKit.getMediaInformation(path);
      return [
        for (final s in session.getMediaInformation()!.getStreams())
          s.getCodec()!,
      ];
    }

    const channel = MethodChannel('hayn/music_removal');
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      if (call.method != 'process')
        return call.method == 'progress' ? .5 : null;
      final out = (call.arguments as Map)['outputAudioPath']! as String;
      await ffmpeg([
        '-f', 'lavfi', '-i', 'sine=f=220:d=3:sample_rate=44100', //
        '-ac', '1', '-c:a', 'pcm_s16le', out,
      ]);
      return <String, Object>{'outputPath': out};
    });
    try {
      final srt = File('${dir.path}/s.srt')
        ..writeAsStringSync('1\n00:00:00,200 --> 00:00:01,500\nhello\n');
      final sup = File('${dir.path}/p.sup')
        ..writeAsBytesSync(base64Decode(_pgs));
      final made = File('${dir.path}/subtitles.mkv');
      await ffmpeg([
        '-f', 'lavfi', '-i', 'testsrc2=size=320x240:rate=15:duration=3', //
        '-f', 'lavfi', '-i', 'sine=d=3', '-i', srt.path, '-i', sup.path,
        '-map', '0', '-map', '1', '-map', '2', '-map', '2', '-map', '3',
        '-c:v', 'mpeg4', '-c:a', 'aac', '-c:s:0', 'srt', '-c:s:1', 'ass',
        '-c:s:2', 'copy', made.path,
      ]);
      final source = (await GallerySaver.saveVideo(
        made,
        filename: 'hayn-test-subtitles.mkv',
      ))!;
      final before = await streams((await source.file)!.path);
      expect(before, ['mpeg4', 'aac', 'subrip', 'ass', 'hdmv_pgs_subtitle']);

      final task = MusicRemovalTask(
        input: MusicRemovalInput.video(assetId: source.id),
      );
      final events = await task.run().toList();
      expect(events.last, isA<TaskSucceeded>());

      final saved = (await AssetEntity.fromId(task.outputAssetIds.single))!;
      expect(await saved.titleAsync, 'hayn-test-subtitles_no_music.mkv');
      expect(saved.type, AssetType.video);
      expect((saved.width, saved.height), (320, 240));
      final file = (await saved.file)!;
      expect(await streams(file.path), before);

      final playback = await VideoPlayback.open(file);
      expect(playback.value.duration.inMilliseconds, closeTo(3000, 150));
      await playback.play();
      final wait = Stopwatch()..start();
      while (playback.value.position.inMilliseconds < 300 &&
          wait.elapsed.inSeconds < 15) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(playback.value.position.inMilliseconds, greaterThan(300));
      await playback.close();
      await task.cleanup();
    } finally {
      binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
      await dir.delete(recursive: true);
    }
  }, timeout: const Timeout(Duration(minutes: 3)));
}
