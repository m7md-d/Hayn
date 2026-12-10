import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/app/l10n/app_localizations.dart';
import 'package:hayn/app/l10n/app_localizations_en.dart';
import 'package:hayn/app/theme/app_theme.dart';
import 'package:hayn/core/isolates/task_runner.dart';
import 'package:hayn/features/tasks/presentation/task_detail_screen.dart';
import 'package:hayn/features/video_ops/data/video_compress_task.dart';
import 'package:hayn/features/video_ops/data/video_edit_task.dart';
import 'package:hayn/features/video_ops/data/video_task.dart';
import 'package:hayn/features/video_ops/presentation/video_failure_text.dart';
import 'package:hayn/src/rust/api/video.dart' as rust;

class _DetailRunner extends TaskRunner {
  _DetailRunner(this.task);
  final TaskState task;

  @override
  List<TaskState> build() => [task];
}

class _Compression extends VideoCompressTask {
  _Compression()
    : super(
        assetId: 'test',
        request: rust.VideoCompressRequest(
          codec: rust.VideoCodec.hevc,
          shortSide: 1080,
          fps: 24,
          videoBitrate: BigInt.zero,
          quality: rust.VideoQuality.medium,
          audioBitrate: BigInt.zero,
        ),
      );

  @override
  String? get sourceAssetId => null;
}

void main() {
  final l = AppLocalizationsEn();

  test('a late source change explains why the trim task failed', () {
    final task = TaskState(
      task: VideoEditTask(
        assetId: 'test',
        trim: (start: Duration.zero, end: const Duration(seconds: 1)),
      ),
      status: TaskStatus.failed,
      enqueuedAt: DateTime(2026),
      error: PlatformException(code: 'video-changed'),
    );
    expect(task.videoFailureMessage(l), l.videoSourceChanged);
  });

  test('compression failure gives the stage and omits the native path', () {
    final task = TaskState(
      task: VideoCompressTask(
        assetId: 'test',
        request: rust.VideoCompressRequest(
          codec: rust.VideoCodec.avc,
          shortSide: 0,
          fps: 0,
          videoBitrate: BigInt.zero,
          quality: rust.VideoQuality.medium,
          audioBitrate: BigInt.zero,
        ),
      ),
      status: TaskStatus.failed,
      enqueuedAt: DateTime(2026),
      error: PlatformException(code: 'export', details: '/private/source.mov'),
    );
    expect(task.videoFailureMessage(l), l.videoEncodingFailed);
  });

  test('upscale limit applies to the selected area in either orientation', () {
    expect(canUpscaleVideo(1920, 1080), isTrue);
    expect(canUpscaleVideo(1080, 1920), isTrue);
    expect(canUpscaleVideo(1930, 480), isFalse);
    expect(canUpscaleVideo(1600, 1440), isFalse);
    expect(canUpscaleVideo(0, 480), isFalse);
  });

  test('an upscale error includes the sanitized Android encoder code', () {
    final task = TaskState(
      task: VideoCompressTask.upscale(assetId: 'test'),
      status: TaskStatus.failed,
      enqueuedAt: DateTime(2026),
      error: PlatformException(
        code: 'export',
        message: 'export:ERROR_CODE_ENCODING_FORMAT_UNSUPPORTED',
        details: '/private/source.mov',
      ),
    );
    expect(task.videoFailureMessage(l), contains(l.videoUpscaleFailed));
    expect(
      task.videoFailureMessage(l),
      contains('ERROR_CODE_ENCODING_FORMAT_UNSUPPORTED'),
    );
    expect(task.videoFailureMessage(l), isNot(contains('/private')));
  });

  test(
    'verification identifies the mismatched field and gives both values',
    () {
      final video =
          VideoEditTask(
              assetId: 'test',
              trim: (start: Duration.zero, end: const Duration(seconds: 4)),
            )
            ..targetMedia = const VideoTaskMedia(
              container: 'MP4',
              codec: 'HEVC',
              width: 1920,
              height: 1080,
              durationUs: 4000000,
            )
            ..outputMedia = const VideoTaskMedia(
              container: 'MP4',
              codec: 'HEVC',
              width: 1920,
              height: 1080,
              durationUs: 3267000,
            );
      final task = TaskState(
        task: video,
        status: TaskStatus.failed,
        enqueuedAt: DateTime(2026),
        error: const VideoOutputMismatch(
          dimensions: false,
          duration: true,
          codec: false,
        ),
      );
      final message = task.videoFailureMessage(l)!;
      expect(message, contains('Target duration was 4 s'));
      expect(message, contains('3.267 s'));
      expect(message, isNot(contains('dimensions')));
      expect(task.task.itemCountLabel(l), '1 video');

      final both = TaskState(
        task: video
          ..outputMedia = const VideoTaskMedia(
            container: 'MP4',
            codec: 'H.264',
            width: 1280,
            height: 720,
            durationUs: 3267000,
          ),
        status: task.status,
        enqueuedAt: task.enqueuedAt,
        error: const VideoOutputMismatch(
          dimensions: true,
          duration: true,
          codec: true,
        ),
      ).videoFailureMessage(l)!;
      for (final value in ['1920 × 1080', '1280 × 720', '3.267 s', 'H.264']) {
        expect(both, contains(value));
      }
    },
  );

  test('encoder error includes the system code when it is safe to display', () {
    final task = TaskState(
      task: VideoEditTask(
        assetId: 'test',
        trim: (start: Duration.zero, end: const Duration(seconds: 1)),
      ),
      status: TaskStatus.failed,
      enqueuedAt: DateTime(2026),
      error: PlatformException(
        code: 'export',
        message: 'export:AVFoundationErrorDomain:-11833',
        details: '/private/source.mov',
      ),
    );
    final message = task.videoFailureMessage(l)!;
    expect(message, contains('AVFoundationErrorDomain:-11833'));
    expect(message, isNot(contains('/private')));
  });

  testWidgets('Arabic video details show the failed target and measured file', (
    tester,
  ) async {
    final task = _Compression()
      ..sourceMedia = const VideoTaskMedia(
        container: 'MOV',
        codec: 'H.264',
        width: 3840,
        height: 2160,
        durationUs: 4000000,
        bytes: 6000000,
      )
      ..targetMedia = const VideoTaskMedia(
        container: 'MOV',
        codec: 'HEVC',
        width: 1920,
        height: 1080,
        durationUs: 4000000,
        bytes: 2500000,
        fps: 24,
        bitrate: 4000000,
      )
      ..outputMedia = const VideoTaskMedia(
        container: 'MOV',
        codec: 'HEVC',
        width: 1280,
        height: 720,
        durationUs: 4000000,
        bytes: 2200000,
      );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          taskRunnerProvider.overrideWith(
            () => _DetailRunner(
              TaskState(
                task: task,
                status: TaskStatus.failed,
                enqueuedAt: DateTime.now(),
                error: const VideoOutputMismatch(
                  dimensions: true,
                  duration: false,
                  codec: false,
                ),
              ),
            ),
          ),
        ],
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          locale: const Locale('ar'),
          theme: AppTheme.dark,
          home: TaskDetailScreen(taskId: task.id),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('فيديو واحد'), findsOneWidget);
    expect(find.textContaining('الأبعاد المستهدفة'), findsOneWidget);
    expect(find.textContaining('المدة المستهدفة'), findsNothing);
    await tester.scrollUntilVisible(find.text('الإعدادات المستهدفة'), 180);
    expect(find.text('HEVC'), findsWidgets);
    expect(find.text('1920 × 1080'), findsOneWidget);
    await tester.scrollUntilVisible(find.text('الملف الناتج'), 180);
    expect(find.text('1280 × 720'), findsOneWidget);
  });
}
