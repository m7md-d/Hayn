import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/app/l10n/app_localizations.dart';
import 'package:hayn/app/theme/app_theme.dart';
import 'package:hayn/data/index/index_providers.dart';
import 'package:hayn/data/index/media_index_database.dart';
import 'package:hayn/features/image_ops/data/gallery_saver.dart';
import 'package:hayn/features/library/presentation/asset_detail_screen.dart';
import 'package:hayn/features/library/presentation/providers/library_provider.dart';
import 'package:hayn/features/library/presentation/widgets/asset_video_player.dart';
import 'package:image/image.dart' as img;
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:photo_manager/photo_manager.dart';

// UI-30 follow-up: a video page swiped in shows no timeline inside the video;
// the one bar stays above the filmstrip. UI-34: upscale is grey over 25 MP.
void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('viewer: swipe between videos and upscale over 25 MP', (
    tester,
  ) async {
    expect((await PhotoManager.requestPermissionExtend()).hasAccess, isTrue);
    final docs = await getApplicationDocumentsDirectory();
    final out = await Directory(
      '${docs.path}/preservation-results',
    ).create(recursive: true);
    final clip = File('${docs.path}/video-research/x264_gop30.mp4');
    final a = (await GallerySaver.saveVideo(clip, filename: 'swipe-a.mp4'))!;
    final b = (await GallerySaver.saveVideo(clip, filename: 'swipe-b.mp4'))!;
    final big = await tester.runAsync(
      () async => img.encodeJpg(
        img.Image(width: 6000, height: 5000)
          ..clear(img.ColorRgb8(40, 120, 200)),
        quality: 60,
      ),
    );
    final photo = (await GallerySaver.saveImage(
      big!,
      filename: 'big-30mp.jpg',
    ))!;
    expect(photo.width * photo.height, 30000000);

    final db = MediaIndexDatabase(NativeDatabase.memory());
    final state = ProviderContainer(
      overrides: [mediaIndexDatabaseProvider.overrideWithValue(db)],
    );
    addTearDown(() async {
      state.dispose();
      await db.close();
    });
    await state.read(libraryProvider.notifier).ingestNewAssets([
      photo.id,
      b.id,
      a.id,
    ]);

    Future<void> settle([int frames = 40]) async {
      for (var i = 0; i < frames; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    Future<void> shot(String name) async => File(
      '${out.path}/$name.png',
    ).writeAsBytes(await binding.takeScreenshot(name));

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: state,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: AppTheme.dark,
          locale: const Locale('ar'),
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: AssetDetailScreen(assetId: photo.id),
        ),
      ),
    );
    await settle();
    final l = AppLocalizations.of(
      tester.element(find.byType(AssetDetailScreen)),
    );

    // Upscale: grey; a tap says why and stays here.
    await tester.tap(find.text(l.selectionMore));
    await settle(5);
    final upscale = find.text(l.toolUpscale);
    expect(tester.widget<Text>(upscale).style!.color, Colors.white38);
    await tester.tap(upscale);
    await settle(5);
    expect(find.text(l.upscaleLimit), findsOneWidget);
    expect(find.byType(AssetDetailScreen), findsOneWidget);
    await shot('upscale-grey-ar');
    await tester.tap(find.text(l.selectionMore));
    await settle(30);

    // Go to the first video, then hold a swipe halfway to the second.
    final pager = find.byType(PageView);
    final page = tester.widget<PageView>(pager).controller!;
    page.jumpToPage(1);
    await settle();
    expect(find.byType(VideoPlaybackBar), findsOneWidget);
    // Hold the pager partway to the next video, as during a swipe: the
    // next page is on screen but not yet the current one.
    final start = page.page!;
    final dx = tester.getSize(pager).width * .45;
    final drag = page.position.drag(DragStartDetails(), () {});
    drag.update(
      DragUpdateDetails(
        globalPosition: Offset.zero,
        delta: Offset(-dx, 0),
        primaryDelta: -dx,
      ),
    );
    await settle(10);
    // Toward the next video (a higher page), whatever the text direction.
    if (page.page! - start < .2) {
      drag.update(
        DragUpdateDetails(
          globalPosition: Offset.zero,
          delta: Offset(2 * dx, 0),
          primaryDelta: 2 * dx,
        ),
      );
      await settle(10);
    }
    expect(page.page! - start, inInclusiveRange(.2, .49));
    // Only the host's bar; none inside either video page.
    expect(find.byType(VideoPlaybackBar), findsOneWidget);
    await shot('swipe-between-videos-ar');
    drag.end(DragEndDetails(primaryVelocity: 0));
    await settle(10);
    await tester.pumpWidget(const SizedBox.shrink());
  }, timeout: const Timeout(Duration(minutes: 5)));
}
