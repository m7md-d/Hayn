import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/features/animated/presentation/animation_comparison_player.dart';
import 'package:image/image.dart' as img;

// ANIM-10: both sides of the animated comparison on one clock.
void main() {
  // Red, green, blue, white: a frame is told by its colour.
  const colours = [(255, 0, 0), (0, 255, 0), (0, 0, 255), (255, 255, 255)];

  Uint8List gif({int width = 40, int height = 20, int hundredths = 10}) {
    final encoder = img.GifEncoder();
    for (final (r, g, b) in colours) {
      final frame = img.Image(width: width, height: height)
        ..clear(img.ColorRgb8(r, g, b));
      encoder.addFrame(frame, duration: hundredths);
    }
    return encoder.finish()!;
  }

  Future<int> colourOf(ui.Image image) async {
    final rgba = (await image.toByteData())!;
    final (r, g, b) = (rgba.getUint8(0), rgba.getUint8(1), rgba.getUint8(2));
    return colours.indexWhere(
      (c) =>
          (c.$1 - r).abs() < 30 &&
          (c.$2 - g).abs() < 30 &&
          (c.$3 - b).abs() < 30,
    );
  }

  testWidgets('ready frames when they fit the memory the device allows', (
    tester,
  ) async {
    final player = (await tester.runAsync(
      () => AnimationComparisonPlayer.prepare(
        gif(),
        gif(width: 20, height: 10),
        room: () async => 1 << 30,
      ),
    ))!;
    addTearDown(player.dispose);
    expect(player.frames, ComparisonFrames.ready);
    expect(player.frameCount, 4);
  });

  testWidgets('PNG when ready frames exceed it (40×20 + 20×10, 4 frames: '
      '16000 bytes)', (tester) async {
    final player = (await tester.runAsync(
      () => AnimationComparisonPlayer.prepare(
        gif(),
        gif(width: 20, height: 10),
        room: () async => 15999,
      ),
    ))!;
    addTearDown(player.dispose);
    expect(player.frames, ComparisonFrames.png);
  });

  testWidgets('no figure from the device (simulator): ready frames', (
    tester,
  ) async {
    final player = (await tester.runAsync(
      () => AnimationComparisonPlayer.prepare(
        gif(),
        gif(),
        room: () async => null,
      ),
    ))!;
    addTearDown(player.dispose);
    expect(player.frames, ComparisonFrames.ready);
  });

  testWidgets('files with different frames are refused', (tester) async {
    final three = img.GifEncoder();
    for (final (r, g, b) in colours.take(3)) {
      three.addFrame(
        img.Image(width: 40, height: 20)..clear(img.ColorRgb8(r, g, b)),
        duration: 10,
      );
    }
    final error = await tester.runAsync(() async {
      try {
        await AnimationComparisonPlayer.prepare(gif(), three.finish()!);
        return null;
      } catch (e) {
        return e;
      }
    });
    expect(error, isA<StateError>());
  });

  testWidgets('the frame follows elapsed time, then stops after the plays', (
    tester,
  ) async {
    final player = (await tester.runAsync(
      () => AnimationComparisonPlayer.prepare(gif(), gif()),
    ))!;
    addTearDown(player.dispose);
    // 100 ms a frame, 400 ms a play; the GIF loops forever.
    expect(player.frameAt(Duration.zero), 0);
    expect(player.frameAt(const Duration(milliseconds: 99)), 0);
    expect(player.frameAt(const Duration(milliseconds: 100)), 1);
    expect(player.frameAt(const Duration(milliseconds: 399)), 3);
    expect(player.frameAt(const Duration(milliseconds: 450)), 0);
    expect(player.frameAt(const Duration(seconds: 60, milliseconds: 250)), 2);

    // One repeat: two plays, then the last frame stays.
    final twice = img.GifEncoder(repeat: 1);
    for (final (r, g, b) in colours) {
      twice.addFrame(
        img.Image(width: 40, height: 20)..clear(img.ColorRgb8(r, g, b)),
        duration: 10,
      );
    }
    final bytes = twice.finish()!;
    final limited = (await tester.runAsync(
      () => AnimationComparisonPlayer.prepare(bytes, bytes),
    ))!;
    addTearDown(limited.dispose);
    expect(limited.frameAt(const Duration(milliseconds: 550)), 1);
    expect(limited.frameAt(const Duration(milliseconds: 800)), 3);
    expect(limited.frameAt(const Duration(seconds: 5)), 3);
  });

  for (final mode in ComparisonFrames.values) {
    testWidgets('both sides show the same frame at real speed (${mode.name})', (
      tester,
    ) async {
      final player = (await tester.runAsync(
        () => AnimationComparisonPlayer.prepare(
          gif(),
          gif(width: 20, height: 10),
          room: () async => mode == ComparisonFrames.ready ? null : 0,
        ),
      ))!;
      addTearDown(player.dispose);
      expect(player.frames, mode);
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: Row(
            children: [
              Expanded(
                child: AnimationComparisonSide(player: player, after: false),
              ),
              Expanded(
                child: AnimationComparisonSide(player: player, after: true),
              ),
            ],
          ),
        ),
      );
      player.play(const TestVSync());
      // 20 steps of 50 ms: two and a half plays.
      for (var step = 0; step < 20; step++) {
        await tester.pump(const Duration(milliseconds: 50));
        // PNG decodes are real work: let them land before this frame.
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
        await tester.pump();
        // Handles of our own: the player drops a PNG frame once the next
        // one lands.
        final (before, after) = (player.before?.clone(), player.after?.clone());
        if (before == null || after == null) continue;
        final shown = (await tester.runAsync(
          () async => (await colourOf(before), await colourOf(after)),
        ))!;
        before.dispose();
        after.dispose();
        expect(shown.$1, shown.$2, reason: 'step $step: same frame');
        if (mode == ComparisonFrames.ready) {
          // The clock starts at the first frame after play: 50 ms steps
          // over 100 ms frames.
          expect(shown.$1, step * 50 ~/ 100 % 4, reason: 'step $step');
        }
      }
      final sides = tester
          .widgetList<RawImage>(find.byType(RawImage))
          .map((r) => r.image!.width)
          .toList();
      expect(sides, [40, 20], reason: 'each side shows its own file');
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
}
