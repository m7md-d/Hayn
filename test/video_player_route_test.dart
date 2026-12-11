import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/app/l10n/app_localizations.dart';
import 'package:hayn/app/theme/app_theme.dart';
import 'package:hayn/features/library/presentation/widgets/asset_video_player.dart';
import 'package:hayn/features/library/presentation/widgets/video_playback.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:video_player/video_player.dart';

class _FakePlayback extends VideoPlayback {
  _FakePlayback()
    : super(
        const VideoPlayerValue(
          duration: Duration(seconds: 5),
          size: Size(1920, 1080),
          isInitialized: true,
        ),
      );

  @override
  Widget surface() => const ColoredBox(color: Colors.black);
  @override
  Future<void> play() async => value = value.copyWith(isPlaying: true);
  @override
  Future<void> pause() async => value = value.copyWith(isPlaying: false);
  @override
  Future<void> seekTo(Duration position) async =>
      value = value.copyWith(position: position);
  @override
  Future<void> setVolume(double volume) async {}
  @override
  Future<void> close() async => dispose();
}

void main() {
  late Directory dir;
  late File clip;
  late _FakePlayback playback;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('player-route-');
    clip = await File('${dir.path}/clip.mp4').writeAsBytes([0]);
    playback = _FakePlayback();
    VideoPlayback.debugOpen = (_) async => playback;
  });

  tearDown(() async {
    VideoPlayback.debugOpen = null;
    await dir.delete(recursive: true);
  });

  testWidgets('opening a screen over the player pauses it', (tester) async {
    final navigator = GlobalKey<NavigatorState>();
    await tester.runAsync(() async {
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: navigator,
          theme: AppTheme.light,
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: Scaffold(
            body: AssetVideoPlayer(
              asset: AssetEntity(
                id: 'clip',
                typeInt: 2,
                width: 1920,
                height: 1080,
              ),
              path: clip.path,
            ),
          ),
        ),
      );
      // The player opens its file asynchronously.
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pump();
    await playback.play();
    await tester.pump();
    expect(playback.value.isPlaying, isTrue);

    navigator.currentState!.push(
      MaterialPageRoute<void>(builder: (_) => const Scaffold()),
    );
    await tester.pumpAndSettle();
    expect(playback.value.isPlaying, isFalse);
  });

  testWidgets('the fullscreen button sits at the end of the timeline', (
    tester,
  ) async {
    await tester.runAsync(() async {
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light,
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: Scaffold(
            body: AssetVideoPlayer(
              asset: AssetEntity(
                id: 'clip',
                typeInt: 2,
                width: 1920,
                height: 1080,
              ),
              path: clip.path,
              allowFullscreen: true,
            ),
          ),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pump();
    final button = tester.getRect(find.byIcon(Icons.fullscreen));
    final total = tester.getRect(find.text('0:05'));
    // Level with the timeline's times, after the total duration.
    expect((button.center.dy - total.center.dy).abs(), lessThan(1.5));
    expect(button.left, greaterThan(total.right));
    final player = tester.getRect(find.byType(AssetVideoPlayer));
    expect(player.bottom - button.bottom, lessThan(40));
  });

  Future<void> pumpPlayer(
    WidgetTester tester, {
    Locale locale = const Locale('en'),
    VoidCallback? onTap,
    bool controlsVisible = true,
    VideoControlsSlot? controls,
    bool inlineTimeline = true,
  }) async {
    await tester.runAsync(() async {
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light,
          locale: locale,
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: Scaffold(
            body: AssetVideoPlayer(
              asset: AssetEntity(
                id: 'clip',
                typeInt: 2,
                width: 1920,
                height: 1080,
              ),
              path: clip.path,
              allowFullscreen: true,
              onTap: onTap,
              controlsVisible: controlsVisible,
              controls: controls,
              inlineTimeline: inlineTimeline,
            ),
          ),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pump();
  }

  testWidgets('the fullscreen button stays on the right in Arabic', (
    tester,
  ) async {
    await pumpPlayer(tester, locale: const Locale('ar'));
    final button = tester.getRect(
      find.ancestor(
        of: find.byIcon(Icons.fullscreen),
        matching: find.byType(IconButton),
      ),
    );
    final total = tester.getRect(find.text('0:05'));
    final elapsed = tester.getRect(find.text('0:00'));
    final player = tester.getRect(find.byType(AssetVideoPlayer));
    expect(player.right - button.right, lessThan(4));
    expect(total.right, lessThanOrEqualTo(button.left));
    expect(elapsed.right, lessThan(total.left));
  });

  testWidgets('a tap outside the centre goes to the host, not the video', (
    tester,
  ) async {
    var taps = 0;
    await pumpPlayer(tester, onTap: () => taps++);
    final player = tester.getRect(find.byType(AssetVideoPlayer));
    await tester.tapAt(player.topLeft + const Offset(40, 120));
    await tester.pump();
    expect(taps, 1);
    expect(playback.value.isPlaying, isFalse);

    await tester.tap(find.byIcon(Icons.play_arrow_rounded));
    await tester.pump();
    expect(taps, 1);
    expect(playback.value.isPlaying, isTrue);
    // While the host shows its controls, the centre button pauses.
    await tester.tap(find.byIcon(Icons.pause_rounded));
    await tester.pump();
    expect(playback.value.isPlaying, isFalse);
  });

  testWidgets('hidden host controls hide the centre button', (tester) async {
    await pumpPlayer(tester, onTap: () {}, controlsVisible: false);
    await tester.pump(const Duration(milliseconds: 300));
    final button = tester.widget<AnimatedOpacity>(
      find
          .ancestor(
            of: find.byIcon(Icons.play_arrow_rounded),
            matching: find.byType(AnimatedOpacity),
          )
          .first,
    );
    expect(button.opacity, 0);
  });

  testWidgets('a host slot takes the timeline out of the player', (
    tester,
  ) async {
    final slot = VideoControlsSlot();
    addTearDown(slot.dispose);
    await pumpPlayer(tester, controls: slot);
    await tester.pump();
    expect(slot.value, isNotNull);
    expect(slot.value!.playback, same(playback));
    expect(slot.value!.fullscreen, isNotNull);
    expect(find.byType(VideoPlaybackBar), findsNothing);
  });

  testWidgets('a viewer page that is not current draws no timeline', (
    tester,
  ) async {
    // The page being swiped in has no slot yet; the old timeline inside the
    // video must not appear on it.
    await pumpPlayer(tester, inlineTimeline: false);
    await tester.pump();
    expect(find.byType(VideoPlaybackBar), findsNothing);
  });

  testWidgets('the play button fades after a short idle during playback', (
    tester,
  ) async {
    await pumpPlayer(tester, onTap: () {});
    double opacity(IconData icon) => tester
        .widget<AnimatedOpacity>(
          find
              .ancestor(
                of: find.byIcon(icon),
                matching: find.byType(AnimatedOpacity),
              )
              .first,
        )
        .opacity;
    await tester.tap(find.byIcon(Icons.play_arrow_rounded));
    await tester.pump();
    expect(opacity(Icons.pause_rounded), 1);
    await tester.pump(const Duration(milliseconds: 2400));
    expect(opacity(Icons.pause_rounded), 1);
    await tester.pump(const Duration(milliseconds: 200));
    expect(opacity(Icons.pause_rounded), 0);
    // Paused, it stays.
    await playback.pause();
    await tester.pump(const Duration(seconds: 3));
    expect(opacity(Icons.play_arrow_rounded), 1);
  });

  testWidgets('the poster holds the frame while opening and stays beneath', (
    tester,
  ) async {
    final opened = Completer<VideoPlayback>();
    VideoPlayback.debugOpen = (_) => opened.future;
    const poster = ColoredBox(key: ValueKey('poster'), color: Colors.red);
    await tester.runAsync(() async {
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light,
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: Scaffold(
            body: AssetVideoPlayer(
              asset: AssetEntity(
                id: 'clip',
                typeInt: 2,
                width: 1920,
                height: 1080,
              ),
              path: clip.path,
              poster: poster,
            ),
          ),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pump();
    // Opening: the poster, not a spinner.
    expect(find.byKey(const ValueKey('poster')), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);

    await tester.runAsync(() async {
      opened.complete(playback);
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pump();
    // Open: the surface is drawn over the poster, which stays beneath it.
    final stack = find
        .ancestor(
          of: find.byKey(const ValueKey('poster')),
          matching: find.byType(Stack),
        )
        .first;
    final layers = tester.widget<Stack>(stack).children;
    expect(layers.length, 2);
    expect(
      find.descendant(of: stack, matching: find.byType(ColoredBox)),
      findsAtLeastNWidgets(2),
    );
    expect(find.byIcon(Icons.play_arrow_rounded), findsWidgets);
  });
}
