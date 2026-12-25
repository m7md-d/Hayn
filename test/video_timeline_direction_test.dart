import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/app/l10n/app_localizations.dart';
import 'package:hayn/app/theme/app_theme.dart';
import 'package:hayn/features/video_ops/presentation/widgets/video_timeline.dart';

class _Host extends StatefulWidget {
  const _Host({required this.taps, this.lower = 0, this.upper});
  final List<double> taps;
  final double lower;
  final double? upper;
  @override
  State<_Host> createState() => _HostState();
}

class _HostState extends State<_Host> {
  double start = 2;
  double end = 5;

  @override
  Widget build(BuildContext context) => Center(
    child: SizedBox(
      // 360 px of strip: 36 px per second for a 10 s video.
      width: 384,
      child: VideoTimeline(
        duration: 10,
        start: start,
        end: end,
        onChanged: (s, e, _) => setState(() {
          start = s;
          end = e;
        }),
        onTapPosition: widget.taps.add,
        lower: widget.lower,
        upper: widget.upper,
      ),
    ),
  );
}

Future<_HostState> _pumpHost(
  WidgetTester tester, {
  List<double>? taps,
  double lower = 0,
  double? upper,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: AppTheme.light,
      locale: const Locale('ar'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(
        body: _Host(taps: taps ?? [], lower: lower, upper: upper),
      ),
    ),
  );
  return tester.state<_HostState>(find.byType(_Host));
}

void main() {
  testWidgets('pushing past an edge stores nothing: reversing moves at once', (
    tester,
  ) async {
    final host = await _pumpHost(tester);
    final range = find.byKey(const ValueKey('trim-range'));
    final gesture = await tester.startGesture(tester.getCenter(range));
    await gesture.moveBy(const Offset(400, 0));
    await tester.pump();
    expect(host.start, closeTo(7, 1e-9));
    expect(host.end, closeTo(10, 1e-9));
    // The same finger, without lifting: one second back is one second.
    await gesture.moveBy(const Offset(-36, 0));
    await tester.pump();
    expect(host.start, closeTo(6, 1e-9));
    await gesture.moveBy(const Offset(-1000, 0));
    await gesture.moveBy(const Offset(36, 0));
    await tester.pump();
    expect(host.start, closeTo(1, 1e-9));
    expect(host.end, closeTo(4, 1e-9));
    await gesture.up();
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('the range stays inside the limits with its length', (
    tester,
  ) async {
    final host = await _pumpHost(tester, lower: 1, upper: 8);
    final range = find.byKey(const ValueKey('trim-range'));
    final gesture = await tester.startGesture(tester.getCenter(range));
    await gesture.moveBy(const Offset(-400, 0));
    await tester.pump();
    expect(host.start, closeTo(1, 1e-9));
    expect(host.end, closeTo(4, 1e-9));
    await gesture.moveBy(const Offset(400, 0));
    await tester.pump();
    expect(host.start, closeTo(5, 1e-9));
    expect(host.end, closeTo(8, 1e-9));
    await gesture.up();

    // A handle stops at the limit too, and comes back at once.
    final handle = await tester.startGesture(
      tester.getCenter(find.byKey(const ValueKey('trim-start'))),
    );
    await handle.moveBy(const Offset(-400, 0));
    await tester.pump();
    expect(host.start, closeTo(1, 1e-9));
    await handle.moveBy(const Offset(36, 0));
    await tester.pump();
    expect(host.start, closeTo(2, 1e-9));
    await handle.up();
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('dragging inside the range moves it and keeps its length', (
    tester,
  ) async {
    final taps = <double>[];
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        locale: const Locale('ar'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(body: _Host(taps: taps)),
      ),
    );
    final host = tester.state<_HostState>(find.byType(_Host));
    final range = find.byKey(const ValueKey('trim-range'));

    Future<void> drag(double dx) async {
      final gesture = await tester.startGesture(tester.getCenter(range));
      // Pass the touch slop first so only the measured move counts.
      await gesture.moveBy(const Offset(30, 0));
      await gesture.moveBy(const Offset(-30, 0));
      await gesture.moveBy(Offset(dx, 0));
      await gesture.up();
      await tester.pump();
    }

    await drag(72);
    expect(host.start, closeTo(4, 1e-9));
    expect(host.end, closeTo(7, 1e-9));

    // Left as well; the range is right-to-left in neither language.
    await drag(-36);
    expect(host.start, closeTo(3, 1e-9));
    expect(host.end, closeTo(6, 1e-9));

    // Past the end it stops at the video edge with the same length.
    await drag(400);
    expect(host.start, closeTo(7, 1e-9));
    expect(host.end, closeTo(10, 1e-9));
    await drag(-1000);
    expect(host.start, 0);
    expect(host.end, closeTo(3, 1e-9));

    // A tap inside the range still moves the playhead.
    await tester.tap(range);
    expect(taps.single, closeTo(1.5, 1e-9));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('preview frames run left to right in Arabic like the handles', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        locale: const Locale('ar'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: Center(
            child: SizedBox(
              width: 360,
              child: VideoTimeline(
                path: 'missing.mp4',
                duration: 10,
                start: 0,
                end: 10,
                onChanged: (_, _, _) {},
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(
      Directionality.of(tester.element(find.byType(VideoTimeline))),
      TextDirection.rtl,
    );

    // Children are built in time order; the earliest must sit on the left,
    // where the start handle and time zero are.
    final frames = find.descendant(
      of: find.byType(VideoTimeline),
      matching: find.byType(Expanded),
    );
    expect(frames, findsNWidgets(8));
    final first = tester.getTopLeft(frames.first).dx;
    final last = tester.getTopLeft(frames.last).dx;
    expect(first, lessThan(last));
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
