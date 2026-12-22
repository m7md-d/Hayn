import 'dart:async';
import 'dart:io';

import 'package:ffmpeg_kit_flutter_new_min/abstract_session.dart';
import 'package:ffmpeg_kit_flutter_new_min/src/ffmpeg_kit_factory.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show Int64List;
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/app/l10n/app_localizations.dart';
import 'package:hayn/app/theme/app_theme.dart';
import 'package:hayn/core/darklib/darklib.dart';
import 'package:hayn/features/video_ops/presentation/widgets/video_timeline.dart';
import 'package:hayn/src/rust/frb_generated.dart';

// T1/T2: the trim strip's thumbnails do not wait for the frame index; the
// index comes from the sample tables; FFprobe, where it must, runs after the
// thumbnails already asked for (FFprobe and FFmpeg sessions do not overlap
// here, UI follow-up 2026-12-08) and stops with the strip.

class _Api extends Fake implements DarkLibApi {
  Completer<Int64List?> times = Completer();

  @override
  Future<Int64List?> crateApiVideoVideoFrameTimes({required String path}) =>
      times.future;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const ffmpeg = MethodChannel('flutter.arthenica.com/ffmpeg_kit');
  const events = MethodChannel('flutter.arthenica.com/ffmpeg_kit_event');
  const paths = MethodChannel('plugins.flutter.io/path_provider');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final api = _Api();
  late Directory temp;
  var nextId = 500;
  late List<int> stills;
  late List<List<String>> stillArgs;
  late List<int> probes;
  late List<int> cancels;
  final finished = <int>{};

  setUpAll(() async {
    DarkLib.initMock(api: api);
    // Cached for the process: made here, not in one test's fake clock, or
    // the next test awaits a future whose zone no longer runs.
    await DarkLibCore.ensureReady();
    temp = await Directory.systemTemp.createTemp('timeline-index-');
  });
  tearDownAll(() => temp.delete(recursive: true));
  setUp(() {
    api.times = Completer();
    stills = [];
    stillArgs = [];
    probes = [];
    cancels = [];
    finished.clear();
    messenger.setMockMethodCallHandler(events, (_) async => null);
    messenger.setMockMethodCallHandler(paths, (_) async => temp.path);
    messenger.setMockMethodCallHandler(ffmpeg, (call) async {
      switch (call.method) {
        case 'ffmpegSession':
          stillArgs.add(
            ((call.arguments as Map)['arguments'] as List).cast<String>(),
          );
          stills.add(++nextId);
          return {'sessionId': nextId, 'createTime': 0};
        case 'ffprobeSession':
          probes.add(++nextId);
          return {'sessionId': nextId, 'createTime': 0};
        case 'cancelSession':
          cancels.add((call.arguments as Map)['sessionId'] as int);
          return null;
        case 'getPlatform' || 'getArch':
          return 'test';
        case 'isLTSBuild':
          return false;
        case 'getExternalLibraries':
          return <String>[];
        case 'abstractSessionGetReturnCode':
          return 1; // no picture: the strip shows nothing there
        default:
          return null;
      }
    });
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(ffmpeg, null);
    messenger.setMockMethodCallHandler(events, null);
    messenger.setMockMethodCallHandler(paths, null);
  });

  Future<void> pumpStrip(WidgetTester tester) => tester.pumpWidget(
    MaterialApp(
      theme: AppTheme.light,
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(
        body: Center(
          child: SizedBox(
            width: 384,
            child: VideoTimeline(
              path: '/v.mp4',
              duration: 10,
              start: 2,
              end: 5,
              onChanged: (_, _) {},
            ),
          ),
        ),
      ),
    ),
  );

  /// Lets real I/O and the channel answer, finishing each still once.
  Future<void> settle(WidgetTester tester, {int rounds = 6}) async {
    for (var i = 0; i < rounds; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();
      for (final id in [...stills]) {
        if (finished.add(id)) {
          FFmpegKitFactory.getFFmpegSessionCompleteCallback(id)?.call(
            AbstractSession.createFFmpegSessionFromMap({
              'sessionId': id,
              'command': '-still',
            }),
          );
        }
      }
    }
  }

  testWidgets('a thumbnail is read before the index completes', (tester) async {
    await pumpStrip(tester);
    await settle(tester);
    expect(stills, isNotEmpty, reason: 'thumbnails waited for the index');
    expect(probes, isEmpty, reason: 'no FFprobe for a file DarkVid reads');
    api.times.complete(
      Int64List.fromList([for (var i = 0; i < 300; i++) i * 33333]),
    );
    await settle(tester, rounds: 20);
    // The 8 strip positions, each read once, the index does not read them
    // again: each is the keyframe before its time, one frame decoded.
    expect(stills, hasLength(8));
    expect(
      stillArgs,
      everyElement(
        containsAllInOrder(['-noaccurate_seek', '-skip_frame', 'nokey', '-ss']),
      ),
    );
    await tester.pumpWidget(const SizedBox.shrink());
  });

  // T2 (user decision 2026-12-20): holding a handle zooms to single frames,
  // which the user asks for to trim to the frame: those are exact.
  testWidgets('the zoom reads exact frames, the strip keyframes', (
    tester,
  ) async {
    await pumpStrip(tester);
    api.times.complete(
      Int64List.fromList([for (var i = 0; i < 300; i++) i * 33333]),
    );
    await settle(tester, rounds: 20);
    final strip = stillArgs.length;
    final hold = await tester.startGesture(
      tester.getCenter(find.byKey(const ValueKey('trim-start'))),
    );
    await tester.pump(const Duration(milliseconds: 450));
    await settle(tester, rounds: 20);
    final zoom = stillArgs.skip(strip).toList();
    expect(zoom, isNotEmpty, reason: 'the hold did not zoom');
    expect(zoom, everyElement(isNot(contains('-skip_frame'))));
    // Ten distinct frames around the handle, not one keyframe ten times.
    expect(
      zoom.map((a) => a[a.indexOf('-ss') + 1]).toSet().length,
      zoom.length,
    );
    await hold.up();
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('FFprobe after the thumbnails asked, stopped with the strip', (
    tester,
  ) async {
    await pumpStrip(tester);
    await settle(tester, rounds: 2);
    final before = stills.length;
    expect(before, isNonZero);
    api.times.complete(null); // the tables do not settle it
    await settle(tester, rounds: 40);
    expect(probes, hasLength(1));
    // Nothing after the FFprobe session started until it ends.
    final atProbe = stills.length;
    await settle(tester, rounds: 4);
    expect(stills.length, atProbe, reason: 'FFmpeg and FFprobe overlapped');
    await tester.pumpWidget(const SizedBox.shrink());
    await settle(tester, rounds: 2);
    expect(cancels, contains(probes.single));
    // The cancel waits for the session's end, as for any FFmpeg run.
    FFmpegKitFactory.getFFprobeSessionCompleteCallback(probes.single)!(
      AbstractSession.createFFprobeSessionFromMap({
        'sessionId': probes.single,
        'command': '-probe',
      }),
    );
    await settle(tester, rounds: 2);
    await tester.pump(const Duration(milliseconds: 100));
  });
}
