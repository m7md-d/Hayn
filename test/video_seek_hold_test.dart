import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/features/library/presentation/widgets/video_playback.dart';
import 'package:video_player/video_player.dart';

/// A player whose seeks land when the test says so.
class _Slow extends VideoPlayback {
  _Slow()
    : super(
        const VideoPlayerValue(
          duration: Duration(seconds: 30),
          isInitialized: true,
        ),
      );
  final landing = <Completer<void>>[];

  @override
  Future<void> seekTo(Duration position) => holdWhile(position, () {
    landing.add(Completer());
    return landing.last.future;
  });

  /// The player reports where it really is.
  void polled(int seconds) =>
      show(value.copyWith(position: Duration(seconds: seconds)));

  @override
  Widget surface() => const SizedBox();
  @override
  Future<void> play() async {}
  @override
  Future<void> pause() async {}
  @override
  Future<void> setVolume(double volume) async {}
  @override
  Future<void> close() async => dispose();
}

void main() {
  test('the bar follows the finger, not the landing seek (AUD-52)', () async {
    final p = _Slow();
    int shown() => p.value.position.inSeconds;

    final first = p.seekTo(const Duration(seconds: 10));
    expect(shown(), 10, reason: 'at once');
    p.polled(0);
    expect(shown(), 10, reason: 'an old sample does not pull it back');

    final second = p.seekTo(const Duration(seconds: 20));
    p.landing[0].complete();
    await first;
    p.polled(10);
    expect(shown(), 20, reason: 'a replaced seek does not decide');

    p.landing[1].complete();
    await second;
    p.polled(21);
    expect(shown(), 21, reason: 'the player leads again');

    final failed = p.seekTo(const Duration(seconds: 99));
    expect(shown(), 30, reason: 'never past the end');
    p.landing[2].completeError(StateError('seek'));
    await expectLater(failed, throwsStateError);
    p.polled(21);
    expect(shown(), 21);
    await p.close();
  });
}
