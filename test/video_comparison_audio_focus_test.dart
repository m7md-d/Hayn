import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/app/l10n/app_localizations.dart';
import 'package:hayn/app/theme/app_theme.dart';
import 'package:hayn/features/library/presentation/widgets/video_playback.dart';
import 'package:hayn/features/video_ops/presentation/widgets/video_review_panel.dart';
// ignore: depend_on_referenced_packages
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

/// video_player on Android, as far as audio focus goes: the mixing option is
/// shared and read when a player is created; a player that does not mix takes
/// the focus when it starts, and Android pauses the one that held it, muted or
/// not (UI-39).
class _AndroidPlayers extends VideoPlayerPlatform {
  bool _mix = false;
  int? _focused;
  final files = <int, String>{};
  final mixes = <int, bool>{};
  final playing = <int>{};
  final volumes = <int, double>{};
  final _events = <int, StreamController<VideoEvent>>{};

  int id(String file) =>
      files.entries.firstWhere((e) => e.value.endsWith(file)).key;

  @override
  Future<void> init() async {}
  @override
  Future<void> setMixWithOthers(bool mixWithOthers) async =>
      _mix = mixWithOthers;

  @override
  Future<int?> createWithOptions(VideoCreationOptions options) async {
    final id = files.length;
    files[id] = options.dataSource.uri!;
    mixes[id] = _mix;
    final events = _events[id] = StreamController<VideoEvent>();
    events.add(
      VideoEvent(
        eventType: VideoEventType.initialized,
        duration: const Duration(seconds: 30),
        size: const Size(640, 360),
      ),
    );
    return id;
  }

  @override
  Stream<VideoEvent> videoEventsFor(int playerId) => _events[playerId]!.stream;

  @override
  Future<void> play(int playerId) async {
    playing.add(playerId);
    if (mixes[playerId]!) return;
    final held = _focused;
    _focused = playerId;
    if (held != null && held != playerId && playing.remove(held)) {
      _events[held]!.add(
        VideoEvent(
          eventType: VideoEventType.isPlayingStateUpdate,
          isPlaying: false,
        ),
      );
    }
  }

  @override
  Future<void> pause(int playerId) async => playing.remove(playerId);
  @override
  Future<void> setVolume(int playerId, double volume) async =>
      volumes[playerId] = volume;
  @override
  Future<void> setLooping(int playerId, bool looping) async {}
  @override
  Future<void> setPlaybackSpeed(int playerId, double speed) async {}
  @override
  Future<void> seekTo(int playerId, Duration position) async {}
  @override
  Future<Duration> getPosition(int playerId) async => Duration.zero;
  @override
  Future<void> dispose(int playerId) async {}
  @override
  Widget buildViewWithOptions(VideoViewOptions options) =>
      const ColoredBox(color: Colors.blue);
}

void main() {
  late _AndroidPlayers players;
  setUp(() => VideoPlayerPlatform.instance = players = _AndroidPlayers());

  testWidgets('the original keeps playing next to the output', (tester) async {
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
              start: Duration.zero,
              crop: null,
              mismatch: null,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.play_arrow_rounded));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    final original = players.id('original.mov');
    final output = players.id('output.mov');
    expect(players.playing, {original, output});
    expect(players.volumes[original], 0);
    // The output still takes the focus: the user's music stops for it.
    expect(players.mixes[output], isFalse);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a player opened after a comparison takes the focus', (_) async {
    await VideoPlayback.open(File('original.mov'), mixAudio: true);
    await VideoPlayback.open(File('viewer.mov'));
    expect(players.mixes[players.id('original.mov')], isTrue);
    expect(players.mixes[players.id('viewer.mov')], isFalse);
  });
}
