import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/app/l10n/app_localizations.dart';
import 'package:hayn/app/theme/app_theme.dart';
import 'package:hayn/core/isolates/task_progress.dart';
import 'package:hayn/core/isolates/task_runner.dart';
import 'package:hayn/features/library/presentation/widgets/id_thumbnail.dart';
import 'package:hayn/features/library/presentation/widgets/video_playback.dart';
import 'package:hayn/features/video_ops/data/video_compress_task.dart';
import 'package:hayn/features/video_ops/data/video_selection.dart';
import 'package:hayn/features/video_ops/presentation/widgets/video_preparation_panel.dart';
import 'package:video_player/video_player.dart';

class _Playback extends VideoPlayback {
  _Playback()
    : super(
        const VideoPlayerValue(
          duration: Duration(seconds: 30),
          size: Size(640, 360),
          isInitialized: true,
        ),
      );

  @override
  Widget surface() =>
      const ColoredBox(key: ValueKey('source-frame'), color: Colors.blue);
  @override
  Future<void> close() async => dispose();
  @override
  Future<void> seekTo(Duration pos) async =>
      value = value.copyWith(position: pos);
  @override
  Future<void> play() async => fail('The frame should follow export progress');
  @override
  Future<void> pause() async {}
  @override
  Future<void> setVolume(double volume) async {}
}

void main() {
  test('upscale policy uses the short edge and requires opt-in above 720', () {
    expect(showVideoUpscale(1280, 720, allowLarge: false), isTrue);
    expect(showVideoUpscale(720, 1280, allowLarge: false), isTrue);
    expect(showVideoUpscale(1280, 721, allowLarge: false), isFalse);
    expect(showVideoUpscale(721, 1280, allowLarge: false), isFalse);
    expect(showVideoUpscale(1280, 721, allowLarge: true), isTrue);
  });

  testWidgets(
    'preparation shows the source and follows encoder time with ETA',
    (tester) async {
      final player = _Playback();
      VideoPlayback.debugOpen = (_) async => player;
      addTearDown(() => VideoPlayback.debugOpen = null);
      final task = VideoCompressTask.upscale(
        assetId: 'progress-sample',
        stagedInput: File('preview.mov'),
        reviewBeforeSave: true,
        sample: (
          start: const Duration(seconds: 5),
          end: const Duration(seconds: 15),
        ),
      );
      final start = DateTime.now().subtract(const Duration(seconds: 7));

      Future<void> show(TaskProgress progress) async {
        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.light,
            locale: const Locale('en'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: VideoPreparationPanel(
                task: task,
                state: TaskState(
                  task: task,
                  status: TaskStatus.running,
                  enqueuedAt: start,
                  startedAt: start,
                  progress: progress,
                ),
              ),
            ),
          ),
        );
        await tester.pump();
      }

      await show(
        const TaskProgress(
          progress: 0,
          phase: 'prepare',
          mediaPosition: Duration(seconds: 5),
        ),
      );
      expect(find.byType(IdThumbnail), findsOneWidget);
      expect(find.byKey(const ValueKey('source-frame')), findsOneWidget);
      expect(find.text('Elapsed'), findsOneWidget);
      expect(find.text('Estimating…'), findsOneWidget);
      expect(player.value.position, const Duration(seconds: 5));

      await show(
        const TaskProgress(
          progress: .5,
          phase: 'process',
          mediaPosition: Duration(seconds: 10),
          estimatedRemaining: Duration(seconds: 20),
        ),
      );
      expect(find.text('50%'), findsOneWidget);
      expect(find.text('Estimated time left'), findsOneWidget);
      expect(find.text('0:20'), findsOneWidget);
      expect(player.value.position, const Duration(seconds: 10));
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
