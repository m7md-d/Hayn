import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ffmpeg_kit_flutter_new_min/abstract_session.dart';
import 'package:ffmpeg_kit_flutter_new_min/src/ffmpeg_kit_factory.dart';
import 'package:flutter/services.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:hayn/features/animated/data/still_frame_source.dart';
import 'package:hayn/features/image_ops/data/source_facts.dart';
import 'package:hayn/src/rust/frb_generated.dart';
import 'package:photo_manager/photo_manager.dart';

// Strict `57c0385 (GREEN) -> HEAD (RED)` host regression tests for `T1`
// (`REV-03`, `REV-04`, `REV-17a`). Runs against the real compiled DarkLib
// library (`--dart-define=DARKLIB_TEST_LIBRARY=...`) and the exact public
// `StillFrameSource.open` API present on both commits.

class _FakeVideoAsset extends AssetEntity {
  _FakeVideoAsset(this._file)
    : super(id: 'v1', typeInt: 2, width: 64, height: 64);

  final File _file;

  @override
  Future<File?> get file async => _file;

  @override
  DateTime get modifiedDateTime => DateTime.fromMillisecondsSinceEpoch(0);
}

class _Mp4Box {
  _Mp4Box(this.type, this.children, this.payload);

  final String type;
  final List<_Mp4Box>? children;
  Uint8List? payload;

  static const _containers = {'moov', 'trak', 'mdia', 'minf', 'stbl', 'edts'};

  static List<_Mp4Box> parseAll(Uint8List bytes) {
    final out = <_Mp4Box>[];
    var pos = 0;
    while (pos + 8 <= bytes.length) {
      final view = ByteData.sublistView(bytes, pos, pos + 8);
      final size = view.getUint32(0);
      final type = ascii.decode(bytes.sublist(pos + 4, pos + 8));
      if (size < 8 || pos + size > bytes.length) break;
      final body = Uint8List.fromList(bytes.sublist(pos + 8, pos + size));
      if (_containers.contains(type)) {
        out.add(_Mp4Box(type, parseAll(body), null));
      } else {
        out.add(_Mp4Box(type, null, body));
      }
      pos += size;
    }
    return out;
  }

  _Mp4Box? child(String t) {
    final list = children;
    if (list == null) return null;
    for (final c in list) {
      if (c.type == t) return c;
    }
    return null;
  }

  Uint8List encode() {
    final bodyBuilder = BytesBuilder(copy: false);
    if (children != null) {
      for (final c in children!) {
        bodyBuilder.add(c.encode());
      }
    } else {
      bodyBuilder.add(payload!);
    }
    final body = bodyBuilder.toBytes();
    final header = Uint8List(8);
    ByteData.view(header.buffer).setUint32(0, 8 + body.length);
    header.setRange(4, 8, ascii.encode(type));
    return (BytesBuilder(copy: false)
          ..add(header)
          ..add(body))
        .toBytes();
  }
}

_Mp4Box _firstVideoTrak(List<_Mp4Box> boxes) {
  final moov = boxes.firstWhere((b) => b.type == 'moov');
  return moov.children!.firstWhere((t) {
    if (t.type != 'trak') return false;
    final hdlr = t.child('mdia')?.child('hdlr')?.payload;
    return hdlr != null &&
        hdlr.length >= 12 &&
        ascii.decode(hdlr.sublist(8, 12)) == 'vide';
  });
}

Uint8List _encodeAll(List<_Mp4Box> boxes) {
  final b = BytesBuilder(copy: false);
  for (final box in boxes) {
    b.add(box.encode());
  }
  return b.toBytes();
}

Uint8List _patchNegativePtsNoEdts(Uint8List src) {
  final boxes = _Mp4Box.parseAll(src);
  final trak = _firstVideoTrak(boxes);
  trak.children!.removeWhere((c) => c.type == 'edts');

  final stbl = trak.child('mdia')!.child('minf')!.child('stbl')!;
  final stts = stbl.child('stts')!.payload!;
  final sttsView = ByteData.sublistView(stts);
  final entries = sttsView.getUint32(4);
  var count = 0;
  var firstDur = 0;
  for (var i = 0; i < entries; i++) {
    final c = sttsView.getUint32(8 + i * 8);
    final d = sttsView.getUint32(12 + i * 8);
    if (i == 0) firstDur = d;
    count += c;
  }
  expect(count, greaterThanOrEqualTo(2));
  expect(firstDur, greaterThan(0));

  final ctts = ByteData(24);
  ctts.setUint8(0, 1); // version 1 (signed offsets)
  ctts.setUint32(4, 2); // entry_count = 2
  ctts.setUint32(8, 1); // sample 0
  ctts.setInt32(12, -firstDur);
  ctts.setUint32(16, count - 1); // samples 1..count-1
  ctts.setInt32(20, -firstDur);

  stbl.children!.removeWhere((c) => c.type == 'ctts');
  stbl.children!.add(_Mp4Box('ctts', null, ctts.buffer.asUint8List()));
  return _encodeAll(boxes);
}

Uint8List _patchFractionalMediaRate(Uint8List src) {
  final boxes = _Mp4Box.parseAll(src);
  final trak = _firstVideoTrak(boxes);
  final elst = trak.child('edts')!.child('elst')!.payload!;
  expect(elst[0], 0);
  expect(elst[16], 0);
  expect(elst[17], 1);
  // media_rate_fraction = 0x8000 -> total media_rate = 1.5x
  elst[18] = 0x80;
  elst[19] = 0x00;
  return _encodeAll(boxes);
}

String _framesJson({required String transfer, required List<double> seconds}) =>
    jsonEncode({
      'streams': [
        {'color_transfer': transfer},
      ],
      'format': {'start_time': '0.000000'},
      'frames': [
        for (final s in seconds)
          {'best_effort_timestamp_time': s.toStringAsFixed(6)},
      ],
      // The FFprobe index reads the packets, without decoding (VID-47).
      'packets': [
        for (final s in seconds)
          {'pts_time': s.toStringAsFixed(6), 'flags': '___'},
      ],
    });

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const ffmpeg = MethodChannel('flutter.arthenica.com/ffmpeg_kit');
  const ffmpegEvents = MethodChannel('flutter.arthenica.com/ffmpeg_kit_event');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  late Directory tempDir;
  late Uint8List baseMp4;
  var probeOutput = '{}';
  var nextId = 100;

  setUpAll(() async {
    const path = String.fromEnvironment('DARKLIB_TEST_LIBRARY');
    if (path.isEmpty) {
      fail('Set DARKLIB_TEST_LIBRARY to the compiled host library');
    }
    await DarkLib.init(externalLibrary: ExternalLibrary.open(path));
    tempDir = await Directory.systemTemp.createTemp('hayn-dev-audit-host-');
    baseMp4 = await File(
      'native/darkvid/tests/fixtures/video_x264_bf.mp4',
    ).readAsBytes();
  });

  tearDownAll(() async {
    DarkLib.dispose();
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  setUp(() {
    probeOutput = '{}';
    messenger.setMockMethodCallHandler(ffmpegEvents, (_) async => null);
    messenger.setMockMethodCallHandler(ffmpeg, (call) async {
      switch (call.method) {
        case 'ffprobeSession':
          return {'sessionId': ++nextId, 'createTime': 0};
        case 'asyncFFprobeSessionExecute':
          final id = (call.arguments as Map)['sessionId'] as int;
          scheduleMicrotask(() {
            FFmpegKitFactory.getFFprobeSessionCompleteCallback(id)?.call(
              AbstractSession.createFFprobeSessionFromMap({
                'sessionId': id,
                'command': '-probe',
              }),
            );
          });
          return null;
        case 'abstractSessionGetReturnCode':
          return 0;
        case 'abstractSessionGetOutput' || 'abstractSessionGetAllLogsAsString':
          return probeOutput;
        case 'getPlatform' || 'getArch':
          return 'test';
        case 'isLTSBuild':
          return false;
        case 'getExternalLibraries':
          return <String>[];
        default:
          return null;
      }
    });
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(ffmpeg, null);
    messenger.setMockMethodCallHandler(ffmpegEvents, null);
  });

  test(
    'REV-03 (T1): StillFrameSource.open rejects avc1 HDR video without colr box',
    () async {
      // PQ in the H.264 SPS VUI, no `colr` (native/darkvid/tests/fixtures):
      // refused whether DarkVid reads the stream or FFprobe does.
      final file = File('${tempDir.path}/rev03.mp4')
        ..writeAsBytesSync(
          File(
            'native/darkvid/tests/fixtures/avc_pq_no_colr.mp4',
          ).readAsBytesSync(),
        );
      probeOutput = _framesJson(
        transfer: 'smpte2084',
        seconds: const [0.0, 0.033333],
      );
      await expectLater(
        StillFrameSource.open(_FakeVideoAsset(file)),
        throwsUnsupportedError,
      );
    },
  );

  test(
    'REV-04 (T1): StillFrameSource.open keeps all 90 frames when ctts v1 starts negative without elst',
    () async {
      final patched = _patchNegativePtsNoEdts(baseMp4);
      final file = File('${tempDir.path}/rev04.mp4')..writeAsBytesSync(patched);
      probeOutput = _framesJson(
        transfer: 'bt709',
        seconds: [for (var i = 0; i < 90; i++) i / 30.0],
      );
      final source = await StillFrameSource.open(_FakeVideoAsset(file));
      addTearDown(source.close);
      expect(source.count, 90);
    },
  );

  test(
    'REV-17a (T1): StillFrameSource.open defers fractional media_rate (1.5x) edit list to FFprobe',
    () async {
      final patched = _patchFractionalMediaRate(baseMp4);
      final file = File('${tempDir.path}/rev17a.mp4')
        ..writeAsBytesSync(patched);
      probeOutput = _framesJson(
        transfer: 'bt709',
        seconds: [for (var i = 0; i < 90; i++) i / 45.0],
      );
      final source = await StillFrameSource.open(_FakeVideoAsset(file));
      addTearDown(source.close);
      expect(source.times[1], 22222);
    },
  );

  group(
    'REV-02 (G1): SourceInspector sizes from the real DarkLib header readers',
    () {
      test('a file without a signature gets no fabricated size', () async {
        final tgaLike = Uint8List(20)
          ..[2] = 2
          ..[12] = 1
          ..[14] = 1
          ..[16] = 0x20; // package:image's TGA reader took this as 32 bpp
        final facts = await SourceInspector.inspect(tgaLike);
        expect((facts.width, facts.height), (null, null));
      });

      test(
        'a TIFF whose IFD chain loops is sized from its first IFD',
        () async {
          final tiff = Uint8List.fromList(
            img.encodeTiff(img.Image(width: 3, height: 2)),
          );
          final data = ByteData.sublistView(tiff);
          final endian = tiff[0] == 0x49 ? Endian.little : Endian.big;
          final ifd = data.getUint32(4, endian);
          final next = ifd + 2 + data.getUint16(ifd, endian) * 12;
          data.setUint32(next, ifd, endian); // the next IFD is this one again
          final facts = await SourceInspector.inspect(
            tiff,
          ).timeout(const Duration(seconds: 5));
          expect((facts.width, facts.height), (3, 2));
          expect(facts.alpha, isFalse); // RGB, no extra sample
        },
      );

      test('GIF and BMP headers give their size', () async {
        final gif = Uint8List.fromList(
          img.encodeGif(img.Image(width: 5, height: 4)),
        );
        final bmp = Uint8List.fromList(
          img.encodeBmp(img.Image(width: 7, height: 6)),
        );
        expect(
          [
            for (final b in [gif, bmp]) await SourceInspector.inspect(b),
          ].map((f) => (f.width, f.height)),
          [(5, 4), (7, 6)],
        );
      });
    },
  );
}
