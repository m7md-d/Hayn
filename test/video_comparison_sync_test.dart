import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/app/l10n/app_localizations.dart';
import 'package:hayn/app/theme/app_theme.dart';
import 'package:hayn/features/library/presentation/widgets/video_playback.dart';
import 'package:hayn/features/video_ops/presentation/widgets/video_review_panel.dart';
import 'package:video_player/video_player.dart';

class _Playback extends VideoPlayback {
  _Playback()
    : super(
        const VideoPlayerValue(
          duration: Duration(seconds: 30),
          size: Size(640, 360),
          isInitialized: true,
        ),
      );

  @override
  bool canSteer = true;
  final speeds = <double>[];
  final seeks = <Duration>[];

  @override
  Widget surface() => const ColoredBox(color: Colors.blue);
  @override
  Future<void> close() async => dispose();
  @override
  Future<void> seekTo(Duration pos) async {
    seeks.add(pos);
    value = value.copyWith(position: pos);
  }

  @override
  Future<void> play() async => value = value.copyWith(isPlaying: true);
  @override
  Future<void> pause() async => value = value.copyWith(isPlaying: false);
  @override
  Future<void> setVolume(double volume) async {}
  @override
  Future<void> setSpeed(double speed) async => speeds.add(speed);

  void at(int millis) =>
      value = value.copyWith(position: Duration(milliseconds: millis));
}

void main() {
  late _Playback before;
  late _Playback after;

  setUp(() {
    before = _Playback();
    after = _Playback();
    VideoPlayback.debugOpen = (file) async =>
        file.path == 'original.mov' ? before : after;
  });
  tearDown(() => VideoPlayback.debugOpen = null);

  Future<void> play(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        locale: const Locale('en'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: VideoComparisonPlayer(
            files: (
              original: File('original.mov'),
              output: File('output.mov'),
              start: const Duration(seconds: 2),
              crop: null,
              mismatch: null,
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.byIcon(Icons.play_arrow_rounded));
    await tester.pump();
    expect(before.value.isPlaying && after.value.isPlaying, isTrue);
  }

  testWidgets('a small start offset is steered by speed, not a seek', (
    tester,
  ) async {
    await play(tester);
    final seeks = before.seeks.length;

    // The original started 100 ms early: it slows down to let the output in.
    after.at(1000);
    before.at(3100);
    await tester.pump(const Duration(milliseconds: 250));
    expect(before.speeds.last, lessThan(1));
    expect(before.seeks.length, seeks);

    // 100 ms late: it speeds up.
    before.at(2900);
    await tester.pump(const Duration(milliseconds: 200));
    expect(before.speeds.last, greaterThan(1));

    // Inside one frame: normal speed again.
    before.at(3005);
    await tester.pump(const Duration(milliseconds: 200));
    expect(before.speeds.last, 1);
    expect(before.seeks.length, seeks);

    // Pausing leaves no nudged rate for the next play.
    before.at(3100);
    await tester.pump(const Duration(milliseconds: 200));
    await tester.tap(find.byIcon(Icons.pause_rounded));
    await tester.pump();
    expect(before.speeds.last, 1);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  // UI-71: on iOS every rate change put the original 60 ms behind.
  testWidgets('players on one clock are left alone unless far apart', (
    tester,
  ) async {
    before.canSteer = false;
    await play(tester);
    final seeks = before.seeks.length;
    after.at(1000);
    before.at(3100);
    await tester.pump(const Duration(milliseconds: 250));
    expect(before.speeds, isEmpty);
    expect(before.seeks.length, seeks);

    before.at(4400);
    await tester.pump(const Duration(milliseconds: 200));
    expect(before.seeks.last, const Duration(seconds: 3));
    expect(before.speeds, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('pausing puts both on the output frame, playing starts there', (
    tester,
  ) async {
    await play(tester);
    // Each player stopped on its own tick.
    after.at(4000);
    before.at(6080);
    await tester.tap(find.byIcon(Icons.pause_rounded));
    await tester.pump();
    expect(after.value.isPlaying || before.value.isPlaying, isFalse);
    expect(after.value.position, const Duration(seconds: 4));
    expect(before.value.position, const Duration(seconds: 6));

    // The output moved while paused (a late sample): play starts both from
    // the output's real position.
    after.at(4040);
    await tester.tap(find.byIcon(Icons.play_arrow_rounded));
    await tester.pump();
    expect(after.seeks.last, const Duration(milliseconds: 4040));
    expect(before.seeks.last, const Duration(milliseconds: 6040));
    expect(before.value.isPlaying && after.value.isPlaying, isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('an offset too large to steer is closed with one seek', (
    tester,
  ) async {
    await play(tester);
    after.at(5000);
    before.at(6400);
    await tester.pump(const Duration(milliseconds: 250));
    expect(before.seeks.last, const Duration(seconds: 7));
    expect(before.value.isPlaying, isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
