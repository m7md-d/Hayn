import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/app/l10n/app_localizations.dart';
import 'package:hayn/app/theme/app_theme.dart';
import 'dart:typed_data';

import 'package:hayn/features/image_ops/data/image_encoder.dart';
import 'package:hayn/features/image_ops/presentation/compress_screen.dart';
import 'package:hayn/features/library/presentation/asset_detail_screen.dart';
import 'package:hayn/features/library/presentation/widgets/album_strip.dart';
import 'package:hayn/features/settings/providers/preferences_providers.dart';
import 'package:hayn/features/library/presentation/widgets/media_thumbnail.dart';
import 'package:hayn/shared/file_size.dart';
import 'package:hayn/shared/widgets/app_bars.dart';
import 'package:hayn/shared/widgets/buttons.dart';
import 'package:photo_manager/photo_manager.dart';

// UI-49: at iOS's largest text size (accessibility XXXL, about 3.1 times)
// fixed heights cut text off. Rows and buttons grow with the text; the
// thumbnail badges, whose room is the tile's, shrink to fit it.

const _largest = 3.1;

void main() {
  const photoChannel = MethodChannel('com.fluttercandies/photo_manager');
  final binding = TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      photoChannel,
      (_) async => null,
    );
  });

  tearDown(() {
    binding.defaultBinaryMessenger.setMockMethodCallHandler(photoChannel, null);
  });

  Future<void> show(WidgetTester tester, Widget child) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(402, 874);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        locale: const Locale('ar'),
        supportedLocales: AppLocalizations.supportedLocales,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: const TextScaler.linear(_largest)),
          child: child!,
        ),
        home: Scaffold(body: Center(child: child)),
      ),
    );
    await tester.pump(const Duration(seconds: 1));
  }

  void expectInside(WidgetTester tester, Finder text, Finder box) {
    // A text box squeezed by its parent keeps the parent's height while the
    // glyphs run past it: compare the laid-out text with its box first.
    final paragraph = tester.renderObject<RenderParagraph>(text);
    expect(
      paragraph.textSize.height,
      lessThanOrEqualTo(paragraph.size.height + .5),
      reason: 'the text is cut: ${paragraph.textSize} in ${paragraph.size}',
    );
    final inner = tester.getRect(text);
    final outer = tester.getRect(box);
    expect(
      inner.top >= outer.top - .5 && inner.bottom <= outer.bottom + .5,
      isTrue,
      reason: '$inner is not inside $outer',
    );
  }

  testWidgets('the album row grows with the text', (tester) async {
    await show(
      tester,
      AlbumStrip(
        albums: [
          AssetPathEntity(id: 'all', name: 'Recents', isAll: true),
          AssetPathEntity(id: 'selfies', name: 'Selfies'),
        ],
        selectedId: null,
        onSelected: (_) {},
      ),
    );
    expect(tester.takeException(), isNull);
    expectInside(tester, find.text('Selfies'), find.byType(AlbumStrip));
  });

  testWidgets('a button grows with its label', (tester) async {
    await show(
      tester,
      Padding(
        padding: const EdgeInsets.all(16),
        child: HaynPrimaryButton(label: 'متابعة', onPressed: () {}),
      ),
    );
    expect(tester.takeException(), isNull);
    expectInside(tester, find.text('متابعة'), find.byType(FilledButton));
  });

  testWidgets('a video tile keeps its size and duration apart', (tester) async {
    await show(
      tester,
      SizedBox.square(
        dimension: 130,
        child: MediaThumbnail(
          id: 'v',
          type: AssetType.video,
          sizeBytes: 833 * 1024,
          durationSeconds: 4,
          isSelected: false,
          isSelecting: false,
          onTap: () {},
          onLongPress: () {},
        ),
      ),
    );
    expect(tester.takeException(), isNull);
    final size = tester.getRect(find.text('833KB'));
    final duration = tester.getRect(find.text('0:04'));
    final tile = tester.getRect(find.byType(MediaThumbnail));
    expect(size.overlaps(duration), isFalse, reason: '$size and $duration');
    for (final badge in [size, duration]) {
      expect(
        tile.contains(badge.topLeft) && tile.contains(badge.bottomRight),
        isTrue,
        reason: '$badge outside $tile',
      );
    }
  });

  testWidgets('a modal header keeps its done button inside it (UI-50)', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(402, 874);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        locale: const Locale('ar'),
        supportedLocales: AppLocalizations.supportedLocales,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: const TextScaler.linear(_largest)),
          child: child!,
        ),
        home: Scaffold(
          appBar: HaynModalAppBar(title: 'ضغط', onDone: () {}, doneLabel: 'تم'),
        ),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    expectInside(tester, find.text('تم'), find.byType(AppBar));
    expectInside(tester, find.text('ضغط'), find.byType(AppBar));
  });

  testWidgets('the compress result keeps both sizes in view (UI-51)', (
    tester,
  ) async {
    await show(
      tester,
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: CompressResultCard(
          encoding: false,
          failed: false,
          beforeBytes: 184,
          encoded: EncodedImage(Uint8List(779), DefaultFormat.heic),
        ),
      ),
    );
    expect(tester.takeException(), isNull);
    final card = find.byType(CompressResultCard);
    for (final size in [formatFileSize(184), formatFileSize(779)]) {
      final text = find.descendant(of: card, matching: find.text(size));
      expect(text, findsOneWidget, reason: size);
      final paragraph = tester.renderObject<RenderParagraph>(text);
      expect(
        paragraph.didExceedMaxLines,
        isFalse,
        reason: '$size is cut short',
      );
      expect(
        paragraph.size.width,
        greaterThanOrEqualTo(paragraph.textSize.width - .5),
        reason: '$size is cut short: ${paragraph.size}',
      );
    }
  });

  testWidgets('a viewer tool shows its whole label (UI-51)', (tester) async {
    await show(
      tester,
      Row(
        children: [
          for (final label in [
            'ضغط',
            'قص',
            'تنظيف بيانات الصورة',
            'رفع دقة الصورة',
          ])
            Expanded(
              child: DetailActionButton(
                icon: Icons.compress,
                label: label,
                onTap: () {},
              ),
            ),
        ],
      ),
    );
    expect(tester.takeException(), isNull);
    for (final label in ['تنظيف بيانات الصورة', 'رفع دقة الصورة']) {
      final paragraph = tester.renderObject<RenderParagraph>(find.text(label));
      expect(paragraph.didExceedMaxLines, isFalse, reason: '$label is cut');
      final cell = tester.getRect(
        find.ancestor(of: find.text(label), matching: find.byType(Expanded)),
      );
      expect(
        tester.getRect(find.text(label)).width,
        lessThanOrEqualTo(cell.width + .5),
        reason: label,
      );
    }
    final clean = tester.getRect(find.text('تنظيف بيانات الصورة'));
    final upscale = tester.getRect(find.text('رفع دقة الصورة'));
    expect(
      clean.inflate(1).overlaps(upscale),
      isFalse,
      reason: 'neighbouring labels touch: $clean $upscale',
    );
  });
}
