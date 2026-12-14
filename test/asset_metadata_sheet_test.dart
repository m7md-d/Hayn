import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/app/l10n/app_localizations.dart';
import 'package:hayn/app/theme/app_theme.dart';
import 'package:hayn/features/library/presentation/widgets/asset_metadata_sheet.dart';
import 'package:photo_manager/photo_manager.dart';

// The info sheet (UI-57 to UI-63): what it shows for a video, in Arabic, and
// how it behaves while the slow facts load or fail.

class _Video extends Fake implements AssetEntity {
  @override
  String get id => 'video-1';
  @override
  AssetType get type => AssetType.video;
  @override
  int get width => 720;
  @override
  int get height => 1280;
  @override
  int get orientatedWidth => 720;
  @override
  int get orientatedHeight => 1280;
  // photo_manager keeps whole seconds: 9.83 s reads as 9.
  @override
  Duration get videoDuration => const Duration(seconds: 9);
  @override
  double? get latitude => null;
  @override
  double? get longitude => null;
  @override
  DateTime get createDateTime => DateTime(2026, 11, 25);
  @override
  String? get title => 'clip.mp4';
  @override
  Future<String> get titleAsync async => 'clip.mp4';
}

/// A video whose async name lookup throws.
class _NamelessVideo extends _Video {
  @override
  Future<String> get titleAsync async => throw PlatformException(code: 'boom');
}

const _sizeChannel = MethodChannel('hayn/media_size');
const _videoChannel = MethodChannel('hayn/video');
const _bytes = 3124756; // 2.98 MB

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  void mockSize() => messenger.setMockMethodCallHandler(
    _sizeChannel,
    (call) async => <String, Object?>{'video-1': _bytes},
  );

  void mockProbe(Future<Object?> Function() answer) =>
      messenger.setMockMethodCallHandler(_videoChannel, (_) => answer());

  tearDown(() {
    messenger.setMockMethodCallHandler(_sizeChannel, null);
    messenger.setMockMethodCallHandler(_videoChannel, null);
  });

  Future<void> show(
    WidgetTester tester, {
    double bottomInset = 0,
    AssetEntity? asset,
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(402, 874);
    tester.view.padding = FakeViewPadding(bottom: bottomInset);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        locale: const Locale('ar'),
        supportedLocales: AppLocalizations.supportedLocales,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: Scaffold(
          body: Align(
            alignment: Alignment.bottomCenter,
            child: SizedBox(
              height: 420,
              child: AssetMetadataSheet(asset: asset ?? _Video()),
            ),
          ),
        ),
      ),
    );
  }

  AppLocalizations l10n(WidgetTester tester) =>
      AppLocalizations.of(tester.element(find.byType(AssetMetadataSheet)));

  RenderParagraph paragraphWith(WidgetTester tester, String part) {
    final finder = find.byWidgetPredicate(
      (w) => w is RichText && w.text.toPlainText().contains(part),
    );
    expect(finder, findsOneWidget, reason: part);
    return tester.renderObject<RenderParagraph>(finder);
  }

  double leftOf(RenderParagraph p, String part) {
    final i = p.text.toPlainText().indexOf(part);
    return p
        .getBoxesForSelection(
          TextSelection(baseOffset: i, extentOffset: i + part.length),
        )
        .first
        .left;
  }

  Future<void> probeAnswers(
    WidgetTester tester, {
    double bottomInset = 0,
  }) async {
    mockSize();
    mockProbe(
      () async => <String, Object?>{
        'codec': 'H.264',
        'fps': 30.0,
        'frames': 295,
      },
    );
    await show(tester, bottomInset: bottomInset);
    await tester.pumpAndSettle();
  }

  testWidgets('values read left to right in Arabic (UI-58)', (tester) async {
    await probeAnswers(tester);
    // 720 × 1280 is width × height; RTL used to show "1280 × 720".
    final size = paragraphWith(tester, '1280');
    expect(leftOf(size, '720'), lessThan(leftOf(size, '1280')));
    final fps = paragraphWith(tester, 'fps');
    expect(leftOf(fps, '30'), lessThan(leftOf(fps, 'fps')));
    final rate = paragraphWith(tester, 'Mbps');
    expect(leftOf(rate, '2'), lessThan(leftOf(rate, 'Mbps')));
  });

  testWidgets('bit rate uses the probed duration, not whole seconds (UI-59)', (
    tester,
  ) async {
    await probeAnswers(tester);
    // 3,124,756 B × 8 / (295 / 30 s) = 2.54 Mbps; 9 whole seconds gave 2.8.
    expect(find.textContaining('2.5 Mbps'), findsOneWidget);
  });

  testWidgets('a video shows no megapixel row (UI-60)', (tester) async {
    await probeAnswers(tester);
    expect(find.text(l10n(tester).metaMegapixels), findsNothing);
  });

  testWidgets('name and size show while the probe is still running (UI-61)', (
    tester,
  ) async {
    mockSize();
    final never = Completer<Object?>();
    mockProbe(() => never.future);
    await show(tester);
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('clip.mp4'), findsOneWidget);
    expect(find.text('video-1'), findsNothing);
    expect(find.textContaining('3.0 MB'), findsOneWidget);
  });

  testWidgets('a failing lookup keeps the rest of the sheet (UI-63)', (
    tester,
  ) async {
    mockSize();
    mockProbe(
      () async => <String, Object?>{
        'codec': 'H.264',
        'fps': 30.0,
        'frames': 295,
      },
    );
    await show(tester, asset: _NamelessVideo());
    await tester.pumpAndSettle();
    // The sync title stands in; the size and probe rows still show.
    expect(find.text('clip.mp4'), findsOneWidget);
    expect(find.text('video-1'), findsNothing);
    expect(find.textContaining('3.0 MB'), findsOneWidget);
    expect(find.text('H.264'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
  });

  testWidgets('the list scrolls to the sheet bottom, under the home bar '
      '(UI-57)', (tester) async {
    await probeAnswers(tester, bottomInset: 34);
    final sheet = tester.getRect(find.byType(AssetMetadataSheet));
    final viewport = tester.getRect(
      find.descendant(
        of: find.byType(AssetMetadataSheet),
        matching: find.byType(Scrollable),
      ),
    );
    expect(viewport.bottom, sheet.bottom);
  });
}
