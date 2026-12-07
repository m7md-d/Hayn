import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:ffmpeg_kit_flutter_new_min/ffmpeg_kit.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/app/l10n/app_localizations.dart';
import 'package:hayn/app/theme/app_theme.dart';
import 'package:hayn/core/isolates/media_task.dart';
import 'package:hayn/core/isolates/task_runner.dart';
import 'package:hayn/features/animated/data/export_still_frame_task.dart';
import 'package:hayn/features/animated/data/photo_animation.dart';
import 'package:hayn/features/animated/data/photo_animation_task.dart';
import 'package:hayn/features/animated/data/still_frame_source.dart';
import 'package:hayn/features/image_ops/data/gallery_saver.dart';
import 'package:hayn/features/library/presentation/asset_detail_screen.dart';
import 'package:hayn/features/settings/providers/preferences_providers.dart';
import 'package:image/image.dart' as img;
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:photo_manager/photo_manager.dart';

import 'animation_editor_test.dart' as editor;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  late Directory evidence;
  late Directory cache;
  late List<PhotoFrame> frames;
  final measurements = <String, Object?>{};
  final album = <Map<String, Object?>>[];
  const privateAlbum = bool.fromEnvironment('HAYN_ANIMATION_QA_PRIVATE_ALBUM');

  setUpAll(() async {
    expect((await PhotoManager.requestPermissionExtend()).hasAccess, isTrue);
    final documents = await getApplicationDocumentsDirectory();
    evidence = await Directory(
      '${documents.path}/animation-qa-results',
    ).create(recursive: true);
    cache = await getTemporaryDirectory();
    frames = [];
    for (var index = 0; index < 3; index++) {
      final image = img.Image(width: 96, height: 72);
      image.clear(
        img.ColorRgb8(
          index == 0 ? 240 : 15,
          index == 1 ? 240 : 15,
          index == 2 ? 240 : 15,
        ),
      );
      final asset = await PhotoManager.editor.saveImage(
        img.encodePng(image),
        filename: 'hayn-qa-source-$index.png',
      );
      frames.add(PhotoFrame(asset.id, 500));
    }
  });

  tearDownAll(() async {
    String? albumTitle;
    if (Platform.isIOS && privateAlbum && album.isNotEmpty) {
      albumTitle = 'Hayn QA ${DateTime.now().millisecondsSinceEpoch}';
      final folder = await PhotoManager.editor.darwin.createAlbum(albumTitle);
      expect(folder, isNotNull);
      for (final record in album) {
        final asset = await AssetEntity.fromId(record['assetId']! as String);
        await PhotoManager.editor.copyAssetToPath(
          asset: asset!,
          pathEntity: folder!,
        );
      }
    }
    await File('${evidence.path}/report.json').writeAsString(
      const JsonEncoder.withIndent('  ').convert({
        'measurements': measurements,
        'album': album,
        if (albumTitle != null) 'albumTitle': albumTitle,
      }),
    );
  });

  group('Animation editor', editor.registerAnimationEditorTests);

  testWidgets(
    'Hayn viewer plays saved GIF, WebP and AVIF and displays extracted stills',
    (tester) async {
      for (final format in PhotoFormat.values) {
        final animation = await _run(
          PhotoAnimationTask(
            PhotoAnimation(
              frames: frames,
              format: format,
              width: 96,
              height: 72,
            ),
          ),
        );
        final name = 'animation.${format.name}';
        await _record(evidence, album, name, animation, kind: 'animation');
        await _viewer(tester, evidence, animation, name, colors: {0, 1, 2});

        final task = ExportStillFrameTask(
          sourceAssetId: animation.id,
          index: 1,
        );
        final still = await _run(task);
        final stillName = 'from-${format.name}.png';
        await _record(evidence, album, stillName, still, kind: 'green');
        await _viewer(tester, evidence, still, stillName, colors: {1});
      }
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );

  testWidgets(
    '1080p60 sample indexes and extracts exact frames at distinct times',
    (tester) async {
      final docs = await getApplicationDocumentsDirectory();
      final input = File('${docs.path}/animation-qa-source.mp4');
      expect(
        await input.exists(),
        isTrue,
        reason: 'Run tool/test_animation_qa.sh',
      );
      final asset = await GallerySaver.saveVideo(
        input,
        filename: 'hayn-qa-bunny.mp4',
      );
      expect(asset, isNotNull);
      final indexed = await _measure(
        measurements,
        'videoIndex',
        () => StillFrameSource.open(asset!, previewEdge: 720),
      );
      try {
        expect(indexed.count, greaterThan(1500));
        expect(indexed.times, orderedEquals(indexed.times.toList()..sort()));
        measurements['videoFrames'] = indexed.count;
        for (final index in [300, 900, 1500]) {
          final time = indexed.times[index];
          final fullSize = index != 1500;
          final name = 'bunny-$index.${fullSize ? 'png' : 'jpg'}';
          final preview = img.decodePng(
            await _measure(
              measurements,
              'preview-$index',
              () => indexed.read(index, previewEdge: 720),
            ),
          )!;
          expect((preview.width, preview.height), (720, 405));
          final result = await _measure(
            measurements,
            'export-$index',
            () => _run(
              ExportStillFrameTask(
                sourceAssetId: asset!.id,
                index: index,
                videoTimestampUs: time,
                maxEdge: fullSize ? null : 720,
                format: fullSize ? DefaultFormat.png : DefaultFormat.jpeg,
              ),
            ),
          );
          await _record(
            evidence,
            album,
            name,
            result,
            kind: 'video-still',
            index: index,
            timestampUs: time,
          );
          await _viewer(tester, evidence, result, name);
        }
      } finally {
        await indexed.close();
      }
    },
    timeout: const Timeout(Duration(minutes: 4)),
  );

  testWidgets('24 square 1080 px frames measure RSS and preserve frame times', (
    _,
  ) async {
    final long = [
      for (var index = 0; index < 24; index++)
        PhotoFrame(frames[index % frames.length].id, 100 + 10 * index),
    ];
    for (final format in PhotoFormat.values) {
      final label = 'batch-${format.name}';
      final asset = await _measure(
        measurements,
        label,
        () => _run(
          PhotoAnimationTask(
            PhotoAnimation(
              frames: long,
              format: format,
              width: 1080,
              height: 1080,
            ),
          ),
        ),
      );
      final name = '$label.${format.name}';
      await _record(evidence, album, name, asset, kind: 'batch');
      final source = await StillFrameSource.open(asset, previewEdge: 96);
      try {
        expect(source.count, long.length);
        final last = img.decodePng(await source.read(23, previewEdge: 96))!;
        expect(_channel(last.getPixel(48, 48)), 2);
      } finally {
        await source.close();
      }
    }
  }, timeout: const Timeout(Duration(minutes: 8)));

  for (final encoding in [false, true]) {
    final phase = encoding ? 'encoding' : 'preparation';
    testWidgets(
      'cancel during $phase stops publication and removes working files',
      (_) async {
        final before = _temporaryAnimations(cache);
        final container = ProviderContainer();
        addTearDown(container.dispose);
        final runner = container.read(taskRunnerProvider.notifier);
        final existingSessions = (await FFmpegKit.listSessions())
            .map((session) => session.getSessionId())
            .toSet();
        final task = PhotoAnimationTask(
          PhotoAnimation(
            frames: [for (var i = 0; i < 48; i++) frames[i % 3]],
            format: PhotoFormat.gif,
            width: 1080,
            height: 1080,
          ),
        );
        TaskState state() => container.read(taskRunnerProvider).single;
        await runner.enqueue(task);
        await _wait(() async {
          if (state().status != TaskStatus.running) {
            fail(
              'Task finished before cancellation during $phase: ${state().error}',
            );
          }
          if (!encoding) {
            final progress = state().progress?.progress ?? 0;
            return progress > 0 && progress < .7;
          }
          for (final session in await FFmpegKit.listSessions()) {
            if (!existingSessions.contains(session.getSessionId()) &&
                (session.getArguments() ?? const <String>[]).any(
                  (argument) => argument.endsWith('frames.ffconcat'),
                ) &&
                (await session.getState()).name == 'running') {
              return true;
            }
          }
          return false;
        }, timeout: const Duration(minutes: 4));
        await _measure(
          measurements,
          'cancel-$phase',
          () => runner.cancel(task.id),
        );
        expect(
          state().status,
          TaskStatus.cancelled,
          reason: '${state().error}',
        );
        expect(task.outputAssetIds, isEmpty);
        expect(_temporaryAnimations(cache), before);
      },
      timeout: const Timeout(Duration(minutes: 5)),
    );
  }
}

Set<String> _temporaryAnimations(Directory cache) => cache
    .listSync()
    .whereType<Directory>()
    .map((d) => d.path)
    .where((p) => p.split('/').last.startsWith('photo-animation-'))
    .toSet();

Future<void> _wait(
  FutureOr<bool> Function() condition, {
  Duration timeout = const Duration(seconds: 15),
}) async {
  final time = Stopwatch()..start();
  while (!await condition()) {
    if (time.elapsed > timeout) fail('Timed out after $timeout');
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
}

Future<T> _measure<T>(
  Map<String, Object?> measurements,
  String name,
  Future<T> Function() body,
) async {
  final start = ProcessInfo.currentRss;
  var peak = start;
  final watch = Stopwatch()..start();
  final sampler = Timer.periodic(const Duration(milliseconds: 20), (_) {
    final rss = ProcessInfo.currentRss;
    if (rss > peak) peak = rss;
  });
  try {
    return await body();
  } finally {
    sampler.cancel();
    final end = ProcessInfo.currentRss;
    if (end > peak) peak = end;
    final row = {
      'ms': watch.elapsedMilliseconds,
      'rssBeforeBytes': start,
      'rssPeakBytes': peak,
      'rssAfterBytes': end,
    };
    measurements[name] = row;
    debugPrint('ANIMATION_QA $name $row');
  }
}

Future<AssetEntity> _run(MediaTask task) async {
  final container = ProviderContainer();
  try {
    await container.read(taskRunnerProvider.notifier).enqueue(task);
    TaskState state() => container.read(taskRunnerProvider).single;
    await _wait(
      () => state().endedAt != null,
      timeout: const Duration(minutes: 4),
    );
    expect(state().status, TaskStatus.completed, reason: '${state().error}');
    return (await AssetEntity.fromId(task.outputAssetIds.single))!;
  } finally {
    container.dispose();
  }
}

Future<void> _record(
  Directory evidence,
  List<Map<String, Object?>> album,
  String name,
  AssetEntity asset, {
  required String kind,
  int? index,
  int? timestampUs,
}) async {
  final bytes = (await asset.originBytes)!;
  await File('${evidence.path}/$name').writeAsBytes(bytes);
  album.add({
    'name': name,
    'assetId': asset.id,
    'filename': await asset.titleAsync,
    'kind': kind,
    'width': asset.orientatedWidth,
    'height': asset.orientatedHeight,
    if (index != null) 'frameIndex': index,
    if (timestampUs != null) 'timestampUs': timestampUs,
  });
}

int _channel(img.Pixel pixel) {
  final channels = [pixel.r, pixel.g, pixel.b];
  final max = channels.reduce((a, b) => a > b ? a : b);
  final min = channels.reduce((a, b) => a < b ? a : b);
  return max > 160 && max - min > 100 ? channels.indexOf(max) : -1;
}

Future<void> _viewer(
  WidgetTester tester,
  Directory evidence,
  AssetEntity asset,
  String name, {
  Set<int>? colors,
}) async {
  final boundary = GlobalKey();
  await tester.pumpWidget(
    ProviderScope(
      child: MaterialApp(
        theme: AppTheme.dark,
        locale: const Locale('en'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: RepaintBoundary(
          key: boundary,
          child: AssetDetailScreen(assetId: asset.id),
        ),
      ),
    ),
  );
  final captures = <int>{};
  final clock = Stopwatch()..start();
  while (clock.elapsed < const Duration(seconds: 8)) {
    await tester.pump(const Duration(milliseconds: 80));
    await Future<void>.delayed(const Duration(milliseconds: 40));
    final render =
        boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    if (render.debugNeedsPaint) continue;
    final image = await render.toImage();
    try {
      final png = (await image.toByteData(format: ui.ImageByteFormat.png))!;
      final bytes = png.buffer.asUint8List(
        png.offsetInBytes,
        png.lengthInBytes,
      );
      final decoded = img.decodePng(bytes)!;
      if (colors == null) {
        // Ignore the loading view: the picture contributes non-black pixels
        // throughout the central part of the detail screen.
        if (decoded.getPixel(decoded.width ~/ 2, decoded.height ~/ 2).r < 18) {
          continue;
        }
        await File('${evidence.path}/hayn-$name.png').writeAsBytes(bytes);
        return;
      }
      final color = _channel(
        decoded.getPixel(decoded.width ~/ 2, decoded.height ~/ 2),
      );
      if (colors.contains(color) && captures.add(color)) {
        await File(
          '${evidence.path}/hayn-$name-$color.png',
        ).writeAsBytes(bytes);
      }
      if (captures.containsAll(colors)) return;
    } finally {
      image.dispose();
    }
  }
  fail('Hayn display for $name: captured $captures, expected $colors');
}
