import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/core/isolates/task_progress.dart';
import 'package:hayn/features/audio/data/music_removal_task.dart';
import 'package:hayn/features/image_ops/data/gallery_saver.dart';
import 'package:hayn/features/video_ops/data/ffmpeg_runner.dart';
import 'package:hayn/features/video_ops/data/remove_audio_task.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:photo_manager/photo_manager.dart';

// AUD-61: removing the sound or the music copies the video, and the copy keeps
// its Dolby Vision configuration and its 360° projection. The video is made
// here and stays in the gallery.

List<int> _box(String type, List<int> body) => [
  ...(ByteData(4)..setUint32(0, 8 + body.length)).buffer.asUint8List(),
  ...type.codeUnits,
  ...body,
];

/// Dolby Vision 8.4, level 4, as an iPhone writes it.
final _dolbyVision = _box('dvvC', [
  1, 0, 0x10, 0x25, 0x40, ...List.filled(19, 0), //
]);
final _projection = _box('proj', [
  ..._box('prhd', List.filled(16, 0)),
  ..._box('equi', List.filled(20, 0)),
]);
final _sphere = [
  ..._box('st3d', List.filled(5, 0)),
  ..._box('sv3d', [
    ..._box('svhd', [0, 0, 0, 0, 0]),
    ..._projection,
  ]),
];

/// [file], whose `moov` is last, with [add] in its video's sample entry.
Uint8List _with(Uint8List file, List<int> add) {
  final view = ByteData.sublistView(file);
  final sizes = <int>[];
  var from = 0;
  var to = file.length;
  for (final type in ['moov', 'trak', 'mdia', 'minf', 'stbl', 'stsd', '']) {
    while (type.isNotEmpty &&
        String.fromCharCodes(file, from + 4, from + 8) != type) {
      from += view.getUint32(from);
      expect(from, lessThan(to), reason: type);
    }
    sizes.add(from);
    to = from + view.getUint32(from);
    from += type == 'stsd' ? 16 : 8;
  }
  for (final at in sizes) {
    view.setUint32(at, view.getUint32(at) + add.length);
  }
  return Uint8List.fromList([...file.take(to), ...add, ...file.skip(to)]);
}

int _count(Uint8List file, List<int> part) {
  var n = 0;
  for (var i = 0; i + part.length <= file.length; i++) {
    var k = 0;
    while (k < part.length && file[i + k] == part[k]) {
      k++;
    }
    if (k == part.length) n++;
  }
  return n;
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  for (final (name, boxes, kept) in [
    ('dolby-vision', _dolbyVision, _dolbyVision),
    // FFmpeg names itself in the box around the projection.
    ('360', _sphere, _projection),
  ]) {
    testWidgets('$name stays without the sound and without the music', (
      _,
    ) async {
      expect((await PhotoManager.requestPermissionExtend()).hasAccess, isTrue);
      final dir = await (await getTemporaryDirectory()).createTemp('boxes-');
      addTearDown(() => dir.delete(recursive: true));
      final plain = '${dir.path}/plain.mp4';
      final sound = '${dir.path}/sound.m4a';
      Future<void> ffmpeg(List<String> args) async =>
          expect(await (await FfmpegRunner.run(args)).success, isTrue);
      const tone = ['-f', 'lavfi', '-i', 'sine=duration=1'];
      await ffmpeg([
        ...['-f', 'lavfi', '-i', 'testsrc2=size=256x128:rate=30:duration=1'],
        ...tone,
        ...['-c:v', 'mpeg4', '-c:a', 'aac', plain],
      ]);
      await ffmpeg([...tone, '-c:a', 'aac', sound]);
      final source = File('${dir.path}/hayn-test-$name.mp4');
      await source.writeAsBytes(_with(await File(plain).readAsBytes(), boxes));

      final asset = (await GallerySaver.saveVideo(
        source,
        filename: 'hayn-test-$name.mp4',
      ))!;
      final muted = RemoveAudioTask(assetId: asset.id, saveToGallery: false);
      expect(await muted.run().last, isA<TaskSucceeded>());
      expect(_count(await muted.outputFile!.readAsBytes(), kept), 1);
      await muted.cleanup();

      final out = '${dir.path}/out.mp4';
      for (final args in MusicRemovalTask.finishCommands(
        pcmPath: null,
        cleanAudioPath: sound,
        sourcePath: source.path,
        muxedPath: out,
      )) {
        await ffmpeg(args);
      }
      expect(_count(await File(out).readAsBytes(), kept), 1);
    });
  }
}
