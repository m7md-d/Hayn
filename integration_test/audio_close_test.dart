import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/app/l10n/app_localizations.dart';
import 'package:hayn/app/theme/app_theme.dart';
import 'package:hayn/core/storage/app_temp_cleanup.dart';
import 'package:hayn/features/audio/data/native_music_remover.dart';
import 'package:hayn/features/audio/presentation/separate_audio_screen.dart';
import 'package:hayn/features/video_ops/data/ffmpeg_runner.dart';
import 'package:integration_test/integration_test.dart';

// REV-25 and VID-53 with the phone's own music engine, no gallery: leaving the screen
// while the engine reads the picked file keeps the file until the engine has
// closed it, then deletes it.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  /// The screen on a made file of [seconds], with the run started.
  Future<File> start(WidgetTester tester, int seconds) async {
    final dir = await AppTempCleanup.temporaryDirectory();
    final audio = File('${dir.path}/hayn_audio_rev25.m4a');
    final made = await FfmpegRunner.run([
      '-v', 'error', '-y', //
      '-f', 'lavfi', '-i', 'sine=f=330:d=$seconds:sample_rate=44100',
      '-c:a', 'aac', '-b:a', '128k', audio.path,
    ]);
    expect(await made.success, isTrue);

    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          theme: AppTheme.light,
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: SeparateAudioScreen(
            audioFile: PickedAudioFile(path: audio.path, name: 'rev25.m4a'),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.byIcon(Icons.music_off_rounded));
    return audio;
  }

  // First: `flutter drive` installs the app, so iOS is still building the
  // models for the Neural Engine and the run waits for them (VID-53).
  testWidgets('Cancel answers at once while the models are prepared', (
    tester,
  ) async {
    final audio = await start(tester, 60);
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    final wait = Stopwatch()..start();
    await tester.tap(find.byIcon(Icons.close_rounded));
    while (find.byIcon(Icons.music_off_rounded).evaluate().isEmpty &&
        wait.elapsed.inSeconds < 30) {
      await tester.pump(const Duration(milliseconds: 5));
    }
    debugPrint('VID53 cancel answered after ${wait.elapsedMilliseconds} ms');
    expect(find.byIcon(Icons.music_off_rounded), findsOneWidget);
    if (Platform.isIOS) expect(wait.elapsedMilliseconds, lessThan(1000));
    expect(audio.existsSync(), isTrue, reason: 'the screen is still open');
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('leaving mid-run deletes the picked audio, after the engine', (
    tester,
  ) async {
    final audio = await start(tester, 60);

    // Past 30%: the bar creeps on its own while the model loads (14 s on an
    // iPhone's first run), so a small number says nothing about the engine.
    final percent = RegExp(r'\b([3-9]\d)\s?%');
    var shown = '';
    for (var i = 0; i < 600 && shown.isEmpty; i++) {
      await tester.pump(const Duration(milliseconds: 100));
      shown = tester
          .widgetList<Text>(find.byType(Text))
          .map((t) => t.data ?? '')
          .firstWhere(percent.hasMatch, orElse: () => '');
    }
    expect(shown, isNotEmpty, reason: 'the engine did not start');

    await tester.pumpWidget(const SizedBox.shrink());
    final kept = audio.existsSync();
    final wait = Stopwatch()..start();
    while (audio.existsSync() && wait.elapsed.inSeconds < 60) {
      await tester.pump(const Duration(milliseconds: 5));
    }
    debugPrint(
      'REV25 left at $shown, kept=$kept, '
      'deleted after ${wait.elapsedMilliseconds} ms',
    );
    expect(kept, isTrue, reason: 'deleted under the running engine');
    expect(audio.existsSync(), isFalse, reason: 'left behind');
  });
}
