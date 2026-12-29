import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:video_player/video_player.dart';

// docs/27-VIDEO-RESEARCH.md: how Android's readers see the frame-numbered
// research videos (exact trim by edit list, edge crop by SPS window or
// `clap`). A measurement, not a pass/fail gate: each line is recorded in
// docs/27. Run via tool/test_android_device.sh with
// HAYN_TEST_TARGET=integration_test/video_research_test.dart and
// HAYN_EXTRA_FIXTURES=test-data/video-research, or tool/test_ios_device.sh on
// an iPhone (it copies test-data/video-research when present).
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('hayn/metadata');

  const files = {
    'x264_gop30.mp4': [0, 2500000],
    'vt_hevc.mp4': [0, 2500000],
    'trimB_x264.mp4': [0, 4990000],
    'trim_vt_hevc.mp4': [0, 4990000],
    'cropL_x264.mp4': [2500000],
    'cropL_vt_hevc.mp4': [2500000],
    'clap_x264.mp4': [2500000],
    'clap_vt_hevc.mp4': [2500000],
    'both_x264.mp4': [2500000],
    'both_vt_hevc.mp4': [2500000],
    'sps4k.mp4': [1500000],
    'sps8k.mp4': [1500000],
  };

  testWidgets('Android readers on the research videos', (_) async {
    final dir = await getTemporaryDirectory();
    final encoders = await channel.invokeListMethod<String>(
      'debugVideoEncoders',
    );
    for (final e in encoders!) {
      debugPrint('ENCODER $e');
    }
    for (final MapEntry(key: name, value: times) in files.entries) {
      // iOS: copied into Documents by tool/test_ios_device.sh; Android:
      // served by tool/test_android_device.sh.
      final File file;
      if (Platform.isIOS) {
        final docs = await getApplicationDocumentsDirectory();
        file = File('${docs.path}/video-research/$name');
      } else {
        file = File('${dir.path}/$name');
        await file.writeAsBytes(await _fixture('video-research/$name'));
      }
      final probe = await channel.invokeMapMethod<String, Object?>(
        'debugVideoProbe',
        {'path': file.path, 'timesUs': times},
      );
      final player = VideoPlayerController.file(file);
      String exo;
      try {
        await player.initialize();
        exo =
            'exo ${player.value.size.width.round()}x'
            '${player.value.size.height.round()} '
            '${player.value.duration.inMilliseconds}ms';
      } catch (e) {
        exo = 'exo error $e';
      } finally {
        await player.dispose();
      }
      final summary = Map.of(probe!)
        ..remove('extractorFormat')
        ..remove('outputFormat');
      debugPrint('PROBE $name $exo ${jsonEncode(summary)}');
    }
  });
}

const _served = String.fromEnvironment('HAYN_FIXTURES');

Future<Uint8List> _fixture(String name) async {
  final client = HttpClient();
  try {
    final response = await (await client.getUrl(
      Uri.parse('$_served/$name'),
    )).close();
    expect(response.statusCode, HttpStatus.ok, reason: name);
    return await consolidateHttpClientResponseBytes(response);
  } finally {
    client.close();
  }
}
