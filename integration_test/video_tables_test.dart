import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/core/darklib/darklib.dart';
import 'package:hayn/core/isolates/task_progress.dart';
import 'package:hayn/features/video_ops/data/ffmpeg_runner.dart';
import 'package:hayn/features/video_ops/data/video_compress_task.dart';
import 'package:hayn/features/video_ops/data/video_edit_task.dart';
import 'package:hayn/features/video_ops/data/video_selection.dart';
import 'package:hayn/features/video_ops/data/video_task.dart';
import 'package:hayn/src/rust/api/video.dart' as rust;
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:video_player/video_player.dart';

// VID-50 on the device: a sample table box or edit list the lossless editor
// cannot rewrite no longer refuses the whole file.
//  1. A video whose picture starts after its sound, compressed whole: the
//     iOS simulator's software H.264 encoder writes `stps` for it, and the
//     output is read back.
//  2. A file with `stps` (Apple's software encoder, from native/darkvid/
//     tests/fixtures) trims without re-encoding and plays.
//  3. The same file with a box no table knows trims re-encoded.
//  4. VID-51: a picture smaller than the hardware encoder takes (S25 Edge:
//     160×96 came out 214×128) is kept at the encoder's size.
// The gallery is faked: nothing is saved to the phone. The `stps` fixture
// comes from Documents/video-tables/ (iPhone) or HAYN_FIXTURES.
void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final messenger = binding.defaultBinaryMessenger;
  const photos = MethodChannel('com.fluttercandies/photo_manager');
  late Directory work;
  final saved = <File>[];

  var encoder = false;

  setUpAll(() async {
    expect(await DarkLibCore.ensureReady(), isTrue);
    work = await (await getTemporaryDirectory()).createTemp('video-tables-');
    // The iOS simulator lists no encoder but has Apple's software one, the
    // encoder that writes `stps`; set before the list is cached. The faked
    // assets' revision (iOS) is the channel's too.
    const channel = VideoEncoderChannel.channel;
    final native = MethodChannel(
      channel.name,
      channel.codec,
      messenger.delegate,
    );
    final listed = await native.invokeMethod<Map<Object?, Object?>>('encoders');
    final none = listed?['avc'] != true && listed?['hevc'] != true;
    encoder = !none || Platform.isIOS;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'encoders' && none) return {'avc': encoder};
      if (call.method == 'revision') return 1;
      return native.invokeMethod<Object?>(call.method, call.arguments);
    });
  });
  tearDownAll(() async {
    if (work.existsSync()) await work.delete(recursive: true);
    // The iPhone's copy of the fixture (devicectl cannot delete it).
    final docs = await getApplicationDocumentsDirectory();
    final copied = Directory('${docs.path}/video-tables');
    if (copied.existsSync()) await copied.delete(recursive: true);
  });

  /// The gallery for one source file: its properties, and saves copied
  /// into [work] instead of the phone's library.
  void gallery(rust.VideoFacts facts) {
    messenger.setMockMethodCallHandler(photos, (call) async {
      final args = call.arguments as Map?;
      switch (call.method) {
        case 'fetchEntityProperties':
          return {
            'id': args?['id'],
            'type': 2,
            'width': facts.width,
            'height': facts.height,
          };
        case 'systemVersion':
          return '35';
        case 'getLatLngAndroidQ':
          return <String, Object?>{};
        case 'getTitleAsync':
          return 'v.mp4';
        case 'saveVideo':
          final out = await File(
            args!['path'] as String,
          ).copy('${work.path}/saved-${saved.length}.mp4');
          saved.add(out);
          return {
            'id': 'out-${saved.length}',
            'type': 2,
            'width': facts.width,
            'height': facts.height,
          };
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(photos, null));
  }

  Future<File> fixture(String name) async {
    final docs = await getApplicationDocumentsDirectory();
    final copied = File('${docs.path}/video-tables/$name');
    final file = File('${work.path}/$name');
    if (copied.existsSync()) return copied.copy(file.path);
    final client = HttpClient();
    try {
      final response = await (await client.getUrl(
        Uri.parse('${const String.fromEnvironment('HAYN_FIXTURES')}/$name'),
      )).close();
      expect(response.statusCode, 200, reason: name);
      await response.pipe(file.openWrite());
    } finally {
      client.close();
    }
    return file;
  }

  Future<File> run(VideoTask task) async {
    try {
      final events = await task.run().toList();
      expect(events.last, isA<TaskSucceeded>(), reason: '$events');
      return saved.last;
    } finally {
      await task.cleanup();
    }
  }

  bool hasEncoder() {
    if (!encoder) debugPrint('VTABLES: no video encoder; not run');
    return encoder;
  }

  Future<Duration> played(File f) async {
    final c = VideoPlayerController.file(f);
    try {
      await c.initialize();
      return c.value.duration;
    } finally {
      await c.dispose();
    }
  }

  bool hasBox(File f, String type) {
    final bytes = f.readAsBytesSync();
    final code = type.codeUnits;
    for (var i = 0; i + 4 <= bytes.length; i++) {
      if (bytes[i] == code[0] &&
          bytes[i + 1] == code[1] &&
          bytes[i + 2] == code[2] &&
          bytes[i + 3] == code[3]) {
        return true;
      }
    }
    return false;
  }

  testWidgets('a video whose picture starts after its sound compresses', (
    _,
  ) async {
    if (!hasEncoder()) return;
    final plain = '${work.path}/plain.mp4';
    final gap = File('${work.path}/gap.mp4');
    for (final args in [
      [
        '-f', 'lavfi', '-i', 'testsrc2=s=320x180:r=30:d=3', //
        '-f', 'lavfi', '-i', 'sine=frequency=440:d=3',
        '-c:v', 'mpeg4', '-q:v', '3', '-c:a', 'aac', plain,
      ],
      // The picture 66.7 ms late: an empty edit leads the video track.
      [
        '-itsoffset', '0.066667', '-i', plain, '-i', plain, //
        '-map', '0:v', '-map', '1:a', '-c', 'copy', gap.path,
      ],
    ]) {
      final run = await FfmpegRunner.run(['-y', ...args]);
      expect(await run.success, isTrue, reason: args.join(' '));
    }
    final facts = await rust.videoFacts(path: gap.path);
    gallery(facts);
    final task = VideoCompressTask(
      assetId: 'gap',
      stagedInput: gap,
      request: rust.VideoCompressRequest(
        codec: rust.VideoCodec.avc,
        shortSide: 0,
        fps: 0,
        videoBitrate: BigInt.zero,
        quality: rust.VideoQuality.low,
        audioBitrate: BigInt.zero,
      ),
    );
    final out = await run(task);
    final read = await rust.videoFacts(path: out.path);
    debugPrint(
      'VTABLES compress: stps ${hasBox(out, 'stps')}, '
      '${read.durationUs} us, ${read.width}x${read.height}',
    );
    expect((read.width, read.height), (320, 180));
    expect(read.durationUs, closeTo(facts.durationUs, 70000));
    expect(read.losslessEdit, isTrue);
  });

  testWidgets('a file with partial sync samples trims without re-encoding', (
    _,
  ) async {
    final src = await fixture('video_apple_sw_stps.mp4');
    expect(hasBox(src, 'stps'), isTrue);
    final facts = await rust.videoFacts(path: src.path);
    expect(facts.losslessEdit, isTrue);
    gallery(facts);
    final out = await run(
      VideoEditTask(
        assetId: 'stps',
        stagedInput: src,
        trim: (start: Duration.zero, end: const Duration(milliseconds: 500)),
      ),
    );
    final read = await rust.videoFacts(path: out.path);
    final shown = await played(out);
    debugPrint(
      'VTABLES lossless: stps ${hasBox(out, 'stps')}, '
      '${read.durationUs} us, player $shown',
    );
    expect(read.durationUs, 500000);
    expect(shown.inMilliseconds, closeTo(500, 40));
  });

  testWidgets('a box no table knows: the trim is re-encoded', (_) async {
    if (!hasEncoder()) return;
    final src = await fixture('video_apple_sw_stps.mp4');
    final bytes = Uint8List.fromList(await src.readAsBytes());
    final at = String.fromCharCodes(bytes).indexOf('stps');
    bytes.setRange(at, at + 4, 'zzzz'.codeUnits);
    final odd = await File('${work.path}/odd.mp4').writeAsBytes(bytes);
    final facts = await rust.videoFacts(path: odd.path);
    expect((facts.losslessEdit, facts.losslessTooLong), (false, false));
    gallery(facts);
    final task = VideoCompressTask.crop(
      assetId: 'odd',
      stagedInput: odd,
      selection: const VideoSelection(
        trim: (start: Duration.zero, end: Duration(milliseconds: 500)),
      ),
    );
    final out = await run(task);
    final read = await rust.videoFacts(path: out.path);
    debugPrint(
      'VTABLES re-encoded: ${task.type} ${read.codec} '
      '${read.durationUs} us ${read.width}x${read.height}',
    );
    expect((read.width, read.height), (320, 180));
    expect(read.durationUs, closeTo(500000, 40000));
    expect(await played(out), isNot(Duration.zero));
  });

  testWidgets('a picture smaller than the encoder takes is not refused', (
    _,
  ) async {
    if (!hasEncoder()) return;
    final tiny = File('${work.path}/tiny.mp4');
    final make = await FfmpegRunner.run([
      '-y', '-f', 'lavfi', '-i', 'testsrc2=s=160x96:r=30:d=2', //
      '-c:v', 'mpeg4', '-q:v', '3', tiny.path,
    ]);
    expect(await make.success, isTrue);
    final facts = await rust.videoFacts(path: tiny.path);
    gallery(facts);
    for (final task in [
      VideoCompressTask(
        assetId: 'tiny',
        stagedInput: tiny,
        request: rust.VideoCompressRequest(
          codec: rust.VideoCodec.avc,
          shortSide: 0,
          fps: 0,
          videoBitrate: BigInt.zero,
          quality: rust.VideoQuality.high,
          audioBitrate: BigInt.zero,
        ),
      ),
      VideoCompressTask.crop(
        assetId: 'tiny',
        stagedInput: tiny,
        selection: const VideoSelection(
          trim: (start: Duration.zero, end: Duration(seconds: 1)),
        ),
      ),
    ]) {
      final out = await run(task);
      final read = await rust.videoFacts(path: out.path);
      debugPrint(
        'VTABLES tiny ${task.type}: ${read.width}x${read.height}, '
        'resized ${task.encoderReport?['encoderResized']}',
      );
      // The planned 160×96, or the encoder's larger size at its shape.
      expect(read.width, greaterThanOrEqualTo(160));
      expect((read.width * 96 - read.height * 160).abs(), lessThan(520));
      expect(await played(out), isNot(Duration.zero));
    }
  });
}
