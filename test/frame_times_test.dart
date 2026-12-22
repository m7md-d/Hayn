import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show Int64List;
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/core/diagnostics/media_diagnostics.dart';
import 'package:hayn/features/video_ops/data/frame_times.dart';
import 'package:hayn/src/rust/api/video.dart';
import 'package:hayn/src/rust/frb_generated.dart';

// T1: the frame index from the sample tables, FFprobe only where they do not
// settle it, and a PQ/HLG video still refused for still frames.

class _Api extends Fake implements DarkLibApi {
  Object? times; // Int64List, null, or an error to throw
  int transfer = 1;
  var facts = 0;

  @override
  Future<Int64List?> crateApiVideoVideoFrameTimes({
    required String path,
  }) async {
    final t = times;
    if (t is Int64List?) return t;
    throw t;
  }

  @override
  Future<VideoFacts> crateApiVideoVideoFacts({required String path}) async {
    facts++;
    return VideoFacts(
      fragmented: false,
      durationUs: 1000000,
      width: 64,
      height: 64,
      rotation: 0,
      codec: 'hvc1',
      tracks: 1,
      hasAudio: false,
      cropStep: 2,
      frameUs: 33333,
      fps: 30,
      videoBitrate: BigInt.zero,
      audioBitrate: BigInt.zero,
      transfer: transfer,
      dolbyVision: false,
      tenBit: false,
      losslessEdit: true,
      losslessTooLong: false,
    );
  }
}

void main() {
  final api = _Api();
  setUpAll(() => DarkLib.initMock(api: api));
  setUp(() {
    api
      ..times = Int64List.fromList([0, 33333, 66667])
      ..transfer = 1
      ..facts = 0;
  });

  test('the tables answer: no FFprobe', () async {
    expect(await VideoFrameTimes.fromTables('/v.mp4'), [0, 33333, 66667]);
  });

  for (final (name, answer) in [
    ('the tables do not settle it', null),
    ('DarkLib cannot read the file', 'unsupported:unreadable file'),
  ]) {
    test('$name: FFprobe, recorded', () async {
      api.times = answer;
      expect(await VideoFrameTimes.fromTables('/v.mp4'), isNull);
      final last = MediaDiagnostics.recent.last;
      expect(
        (last.backend, last.operation, last.code),
        (
          MediaBackend.darklib,
          MediaOperation.probe,
          MediaDiagnosticCode.unsupportedSource,
        ),
      );
    });
  }

  for (final transfer in [16, 18]) {
    test(
      'PQ/HLG ($transfer) refused for still frames, kept for the strip',
      () async {
        api.transfer = transfer;
        await expectLater(
          VideoFrameTimes.fromTables('/v.mp4'),
          throwsUnsupportedError,
        );
        expect(
          await VideoFrameTimes.fromTables('/v.mp4', allowHdr: true),
          hasLength(3),
        );
      },
    );
  }

  test('the strip does not read the facts', () async {
    await VideoFrameTimes.fromTables('/v.mp4', allowHdr: true);
    expect(api.facts, 0);
  });
}
