import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ffmpeg_kit_flutter_new_min/abstract_session.dart';
import 'package:ffmpeg_kit_flutter_new_min/statistics.dart';
import 'package:ffmpeg_kit_flutter_new_min/src/ffmpeg_kit_factory.dart';
import 'package:hayn/core/diagnostics/media_diagnostics.dart';
import 'package:hayn/features/video_ops/data/ffmpeg_runner.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('flutter.arthenica.com/ffmpeg_kit');
  const events = MethodChannel('flutter.arthenica.com/ffmpeg_kit_event');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  var nextId = 100;
  var cancelled = false;
  var failReturnCode = false;
  var failCancel = false;
  var lostCancels = 0;
  var cancelCalls = 0;
  var probeOutput = '{}';
  setUp(() {
    cancelled = false;
    failReturnCode = false;
    failCancel = false;
    lostCancels = 0;
    cancelCalls = 0;
    messenger.setMockMethodCallHandler(events, (_) async => null);
    messenger.setMockMethodCallHandler(channel, (call) async {
      switch (call.method) {
        case 'ffmpegSession':
        case 'ffprobeSession':
          return {'sessionId': ++nextId, 'createTime': 0};
        case 'abstractSessionGetAllLogsAsString':
          return probeOutput;
        case 'getPlatform':
          return 'test';
        case 'getArch':
          return 'test';
        case 'isLTSBuild':
          return false;
        case 'getExternalLibraries':
          return <String>[];
        case 'cancelSession':
          if (failCancel) throw PlatformException(code: 'cancel_rejected');
          cancelCalls++;
          // Android drops a cancel that comes before the engine runs it.
          if (cancelCalls > lostCancels) cancelled = true;
          return null;
        case 'abstractSessionGetReturnCode':
          if (failReturnCode) {
            throw PlatformException(code: 'broken_return_code');
          }
          return cancelled ? 255 : 0;
        default:
          return null;
      }
    });
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    messenger.setMockMethodCallHandler(events, null);
  });

  void finish(int id) {
    final callback = FFmpegKitFactory.getFFmpegSessionCompleteCallback(id)!;
    callback(
      AbstractSession.createFFmpegSessionFromMap({
        'sessionId': id,
        'command': '-test',
      }),
    );
  }

  void finishProbe(int id) {
    FFmpegKitFactory.getFFprobeSessionCompleteCallback(id)!(
      AbstractSession.createFFprobeSessionFromMap({
        'sessionId': id,
        'command': '-probe',
      }),
    );
  }

  // VID-47: the fallback index reads packets in decode order; an edit list
  // flags what it drops D; times count from the stream's start.
  test('the FFprobe index sorts the shown packets from the start', () async {
    probeOutput =
        '{"format":{"start_time":"0.5"},"packets":['
        '{"pts_time":"0.4","flags":"K_D"},'
        '{"pts_time":"0.5","flags":"K__"},'
        '{"pts_time":"0.7","flags":"___"},'
        '{"pts_time":"0.6","flags":"___"},'
        '{"pts_time":"0.6","flags":"___"}]}';
    final runs = <FfmpegRun>[];
    final times = FfmpegRunner.stillFrameTimes(
      '/v.mp4',
      allowHdr: true,
      onStarted: runs.add,
    );
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(runs, hasLength(1), reason: 'packets only: no frame decoded');
    finishProbe(nextId);
    expect(await times, [0, 100000, 200000]);
  });

  test('cancelled, the FFprobe index stops and fails', () async {
    FfmpegRun? run;
    final times = FfmpegRunner.stillFrameTimes(
      '/v.mp4',
      onStarted: (r) => run = r,
    ).then<Object>((t) => t, onError: (Object e) => e);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    final cancel = run!.cancel();
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(cancelled, isTrue, reason: 'the session was asked to stop');
    finishProbe(nextId);
    await cancel;
    expect(await times, isFormatException);
  });

  test('cancellation waits for native completion before returning', () async {
    final run = await FfmpegRunner.run(['-test']);
    var finishedCancelling = false;
    final cancel = run.cancel().then((_) => finishedCancelling = true);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(cancelled, isTrue);
    expect(finishedCancelling, isFalse);
    finish(nextId);
    await cancel;
    expect(await run.success, isFalse);
  });

  test('a cancel lost before the session started is asked again', () async {
    final run = await FfmpegRunner.run(['-test']);
    lostCancels = 2;
    final cancel = run.cancel();
    for (var i = 0; i < 40 && !cancelled; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(cancelled, isTrue, reason: 'the cancel was not repeated');
    expect(cancelCalls, 3);
    finish(nextId);
    await cancel;
    expect(await run.success, isFalse);
  });

  test(
    'completion callback error resolves failure instead of hanging',
    () async {
      final run = await FfmpegRunner.run(['-test']);
      failReturnCode = true;
      finish(nextId);
      expect(await run.success.timeout(const Duration(seconds: 1)), isFalse);
      expect(MediaDiagnostics.recent.last.backend, MediaBackend.ffmpeg);
      expect(MediaDiagnostics.recent.last.code, MediaDiagnosticCode.exception);
    },
  );

  test('successful native completion resolves success', () async {
    final run = await FfmpegRunner.run(['-test']);
    finish(nextId);
    expect(await run.success, isTrue);
  });
  test('progress callbacks remain scoped to their own sessions', () async {
    final a = <int>[];
    final b = <int>[];
    final first = await FfmpegRunner.run(['-first'], onProgress: a.add);
    final firstId = nextId;
    final second = await FfmpegRunner.run(['-second'], onProgress: b.add);
    final secondId = nextId;
    FFmpegKitFactory.getStatisticsCallback(firstId)!(
      Statistics(firstId, 0, 0, 0, 0, 10, 0, 0),
    );
    FFmpegKitFactory.getStatisticsCallback(secondId)!(
      Statistics(secondId, 0, 0, 0, 0, 20, 0, 0),
    );
    expect(a, [10]);
    expect(b, [20]);
    finish(firstId);
    finish(secondId);
    expect(await first.success, isTrue);
    expect(await second.success, isTrue);
  });
  test(
    'failed cancellation still drains native work before reporting failure',
    () async {
      final run = await FfmpegRunner.run(['-test']);
      failCancel = true;
      var returned = false;
      final cancel = run.cancel().then<void>(
        (_) {
          returned = true;
          fail('cancellation failure must be reported');
        },
        onError: (Object error) {
          returned = true;
        },
      );
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(returned, isFalse);
      finish(nextId);
      await cancel;
      expect(returned, isTrue);
    },
  );

  testWidgets(
    'a cancel returns when the session ends, not at the next ask (C3)',
    (tester) async {
      final done = Completer<bool>();
      final run = FfmpegRun.forTest(++nextId, done.future);
      var returned = false;
      unawaited(run.cancel().then((_) => returned = true));
      await tester.pump(); // the first request goes out
      expect(cancelCalls, 1);
      done.complete(false);
      await tester.pump(); // no time passes
      expect(returned, isTrue, reason: 'waited out the retry interval');
      await tester.pump(const Duration(milliseconds: 200));
      expect(cancelCalls, 1, reason: 'asked again after the end');
    },
  );

  test('a long cancel keeps one listener on the session (C3)', () async {
    // The callback does not come for 100 rounds of asking.
    final done = Completer<bool>();
    final session = _Counting(done.future);
    final run = FfmpegRun.forTest(++nextId, session);
    lostCancels = 1 << 30;
    final cancel = run.cancel();
    for (var i = 0; i < 400 && cancelCalls < 100; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(cancelCalls, greaterThanOrEqualTo(100));
    expect(session.listeners, 1, reason: 'listeners grew with the rounds');
    expect(identical(run.cancel(), cancel), isTrue, reason: 'second worker');
    done.complete(false);
    await cancel;
    expect(await run.success, isFalse);
  }, timeout: const Timeout(Duration(seconds: 30)));
}

/// Counts what listens to the session's end.
class _Counting implements Future<bool> {
  _Counting(this._inner);
  final Future<bool> _inner;
  var listeners = 0;

  @override
  Future<R> then<R>(FutureOr<R> Function(bool) onValue, {Function? onError}) {
    listeners++;
    return _inner.then(onValue, onError: onError);
  }

  @override
  Future<bool> whenComplete(FutureOr<void> Function() action) {
    listeners++;
    return _inner.whenComplete(action);
  }

  @override
  Future<bool> catchError(Function onError, {bool Function(Object)? test}) {
    listeners++;
    return _inner.catchError(onError, test: test);
  }

  @override
  Future<bool> timeout(
    Duration limit, {
    FutureOr<bool> Function()? onTimeout,
  }) => _inner.timeout(limit, onTimeout: onTimeout);

  @override
  Stream<bool> asStream() => _inner.asStream();
}
