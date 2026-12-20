import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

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
    // B1: the PNG frames count against the same figure.
    expect(player.heldPngBytes, inExclusiveRange(0, 15999));
  });

  // B1: PNG frames were kept whatever their size, so a long, detailed
  // animation could still exhaust the memory the ready check protected.
  testWidgets('frames read from the files when even PNG exceeds it', (
    tester,
  ) async {
    final player = (await tester.runAsync(
      () => AnimationComparisonPlayer.prepare(
        gif(),
        gif(width: 20, height: 10),
        room: () async => 200, // under the PNG frames of two pairs
      ),
    ))!;
    addTearDown(player.dispose);
    expect(player.frames, ComparisonFrames.stream);
    expect(player.heldPngBytes, 0);
    expect(player.frameCount, 4);
    expect(player.frameAt(const Duration(milliseconds: 250)), 2);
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
          room: () async => switch (mode) {
            ComparisonFrames.ready => null,
            ComparisonFrames.png => 15999,
            ComparisonFrames.stream => 1,
          },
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
        // PNG decodes and file reads are real work: let them land before
        // this frame.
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

  // B2: when one side failed, the other's decoder or frame was never released.
  group('a side that fails releases the other', () {
    late List<_Codec> codecs;
    late List<ui.Image> images;

    Future<ui.Image> picture() async {
      final codec = await ui.instantiateImageCodec(
        Uint8List.fromList(img.encodePng(img.Image(width: 64, height: 64))),
      );
      final image = (await codec.getNextFrame()).image;
      codec.dispose();
      images.add(image);
      return image;
    }

    /// Opens a fake side: [failOpen] throws instead; [failAt] throws on that
    /// frame; each frame is a fresh image.
    Future<ui.Codec> Function(Uint8List, {int? maxEdge}) opener({
      int? failOpenSide,
      int? failFrameSide,
      int failAt = 0,
      Duration openDelay = Duration.zero,
      int repetitions = 0,
    }) {
      var side = 0;
      return (bytes, {maxEdge}) async {
        final me = side++;
        await Future<void>.delayed(me == 0 ? openDelay : Duration.zero);
        if (me == failOpenSide) throw StateError('open $me');
        final codec = _Codec(
          repetitionCount: repetitions,
          frameAt: (i) async {
            if (me == failFrameSide && i == failAt) {
              throw StateError('frame $me');
            }
            return _Frame(await picture());
          },
        );
        codecs.add(codec);
        return codec;
      };
    }

    setUp(() {
      codecs = [];
      images = [];
    });

    void allReleased() {
      expect(codecs.every((c) => c.disposed == 1), isTrue, reason: 'codecs');
      expect(images.every((i) => i.debugDisposed), isTrue, reason: 'images');
    }

    for (final side in [0, 1]) {
      testWidgets('opening side $side fails', (tester) async {
        // The other side opens after the failure, and is still closed.
        await tester.runAsync(() async {
          await expectLater(
            AnimationComparisonPlayer.prepare(
              Uint8List(0),
              Uint8List(0),
              room: () async => null,
              open: opener(
                failOpenSide: side,
                openDelay: const Duration(milliseconds: 20),
              ),
            ),
            throwsStateError,
          );
        });
        expect(codecs, hasLength(1));
        allReleased();
      });

      for (final at in [0, 2]) {
        testWidgets('side $side fails on frame $at', (tester) async {
          await tester.runAsync(() async {
            await expectLater(
              AnimationComparisonPlayer.prepare(
                Uint8List(0),
                Uint8List(0),
                room: () async => null,
                open: opener(failFrameSide: side, failAt: at),
              ),
              throwsStateError,
            );
          });
          expect(images, isNotEmpty);
          allReleased();
        });
      }
    }

    // B2 review: playing PNG frames decoded each pair the same way, so a
    // side that failed left the other's image unreleased.
    for (final failing in [0, 1]) {
      for (final failFirst in [false, true]) {
        testWidgets('a PNG frame whose side $failing fails '
            '${failFirst ? 'before' : 'after'} the other decodes', (
          tester,
        ) async {
          final errors = <Object>[];
          await tester.runAsync(() async {
            var call = 0;
            final player = await AnimationComparisonPlayer.prepare(
              Uint8List(0),
              Uint8List(0),
              // Ready frames 131072 bytes, PNG ones far under.
              room: () async => 100000,
              open: opener(),
              decodePng: (png) async {
                final side = call++ % 2;
                // The failure comes first or last, as asked.
                final failsNow = side == failing;
                await Future<void>.delayed(
                  Duration(milliseconds: failsNow == failFirst ? 1 : 30),
                );
                if (failsNow) throw StateError('decode side $side');
                return picture();
              },
            );
            expect(player.frames, ComparisonFrames.png);
            images.clear(); // the prepare frames, already released
            runZonedGuarded(() => player.play(tester), (e, _) => errors.add(e));
            await Future<void>.delayed(const Duration(milliseconds: 80));
            expect(images, hasLength(1), reason: 'the side that decoded');
            expect(images.single.debugDisposed, isTrue);
            expect(player.before, isNull);
            player.dispose();
          });
          expect(errors.single, isStateError);
        });
      }
    }

    // B1: in stream mode the player owns codecs of its own, opened again at
    // each play; nothing stays open or undisposed after it.
    for (final disposeWhile in ['shown', 'reading']) {
      testWidgets('stream mode releases everything (disposed while '
          '$disposeWhile)', (tester) async {
        final player = (await tester.runAsync(
          () => AnimationComparisonPlayer.prepare(
            Uint8List(0),
            Uint8List(0),
            room: () async => 1,
            open: opener(repetitions: -1),
          ),
        ))!;
        expect(player.frames, ComparisonFrames.stream);
        expect(codecs, hasLength(2), reason: 'the prepare pass');
        player.play(const TestVSync());
        Future<void> run(int steps) async {
          for (var step = 0; step < steps; step++) {
            await tester.pump(const Duration(milliseconds: 50));
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 5)),
            );
          }
        }

        // 4 frames of 100 ms: past one play, so the codecs reopened.
        await run(14);
        expect(codecs.length, greaterThanOrEqualTo(6), reason: 'reopened');
        expect(player.before, isNotNull);
        if (disposeWhile == 'reading') {
          // The next read waits on its frame.
          final last = codecs.last;
          last.hold = Completer<void>();
          await run(3);
          player.dispose();
          last.hold!.complete();
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
        } else {
          player.dispose();
        }
        allReleased();
      });
    }

    // REV-13: a play that ends shows the last frame and lets the files go.
    testWidgets('stream mode, plays run out: last frame, codecs closed', (
      tester,
    ) async {
      final player = (await tester.runAsync(
        () => AnimationComparisonPlayer.prepare(
          Uint8List(0),
          Uint8List(0),
          room: () async => 1,
          open: opener(),
        ),
      ))!;
      addTearDown(player.dispose);
      player.play(const TestVSync());
      for (var step = 0; step < 12; step++) {
        await tester.pump(const Duration(milliseconds: 50));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
      }
      expect(player.index, 3);
      expect(codecs.every((c) => c.disposed == 1), isTrue);
      expect(player.before, isNotNull, reason: 'the last frame stays shown');
    });

    testWidgets('reading the memory left fails on the first frame', (
      tester,
    ) async {
      await tester.runAsync(() async {
        await expectLater(
          AnimationComparisonPlayer.prepare(
            Uint8List(0),
            Uint8List(0),
            room: () async => throw StateError('room'),
            open: opener(),
          ),
          throwsStateError,
        );
      });
      expect(images, hasLength(2));
      allReleased();
    });
  });
}

class _Frame implements ui.FrameInfo {
  _Frame(this.image);
  @override
  final ui.Image image;
  @override
  Duration get duration => const Duration(milliseconds: 100);
}

class _Codec implements ui.Codec {
  _Codec({required this.frameAt, this.repetitionCount = 0});
  final Future<ui.FrameInfo> Function(int index) frameAt;
  int disposed = 0;
  int _next = 0;

  /// Holds the next frame until completed.
  Completer<void>? hold;

  @override
  int get frameCount => 4;
  @override
  final int repetitionCount;
  @override
  Future<ui.FrameInfo> getNextFrame() async {
    final index = _next++;
    await hold?.future;
    return frameAt(index);
  }

  @override
  void dispose() => disposed++;
}
