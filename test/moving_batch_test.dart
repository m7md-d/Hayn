import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/app/l10n/app_localizations.dart';
import 'package:hayn/app/theme/app_theme.dart';
import 'package:hayn/core/capabilities/format_capabilities.dart';
import 'package:hayn/core/isolates/media_task.dart';
import 'package:hayn/core/isolates/task_runner.dart';
import 'package:hayn/data/index/index_providers.dart';
import 'package:hayn/data/index/media_index_database.dart';
import 'package:hayn/features/animated/presentation/animation_comparison.dart';
import 'package:hayn/features/image_ops/data/image_compress_task.dart';
import 'package:hayn/features/image_ops/presentation/compress_screen.dart';
import 'package:hayn/features/library/presentation/providers/asset_entity_cache.dart';
import 'package:hayn/features/settings/providers/preferences_providers.dart';
import 'package:hayn/shared/widgets/widgets.dart';
import 'package:image/image.dart' as img;
import 'package:shared_preferences/shared_preferences.dart';

// AUD-57: a batch compresses its moving images too, so with one in it only
// the formats that keep motion are offered (user decision 2026-12-25). The
// encode itself runs in integration_test/moving_batch_test.dart.

class _Runner extends TaskRunner {
  final tasks = <MediaTask>[];
  @override
  List<TaskState> build() => [];
  @override
  Future<void> enqueue(MediaTask task) async => tasks.add(task);
}

class _JpegDefault extends DefaultFormatNotifier {
  @override
  DefaultFormat build() => DefaultFormat.jpeg;
}

/// The start of an AVIF: a sequence's names the brand `avis`.
Uint8List _avifHead({required bool moving}) => Uint8List.fromList([
  ...[0, 0, 0, 24],
  ...ascii.encode('ftyp${moving ? 'avis' : 'avif'}'),
  ...[0, 0, 0, 0],
  ...ascii.encode('avifmif1'),
  ...List.filled(8, 0),
]);

void main() {
  const photos = MethodChannel('com.fluttercandies/photo_manager');
  const sizes = MethodChannel('hayn/media_size');
  final messenger =
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  tearDown(() {
    messenger.setMockMethodCallHandler(photos, null);
    messenger.setMockMethodCallHandler(sizes, null);
    AssetEntityCache.clear();
  });

  for (final (name, mime, moving) in [
    ('a GIF', 'image/gif', true),
    ('a moving AVIF', 'image/avif', true),
    ('a still AVIF', 'image/avif', false),
  ]) {
    testWidgets('a selection with $name is offered '
        '${moving ? 'only the formats that keep motion' : 'every format'}', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1206, 2622);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      SharedPreferences.setMockInitialValues({});
      messenger.setMockMethodCallHandler(photos, (_) async => null);
      final asked = <String>[];
      messenger.setMockMethodCallHandler(sizes, (call) async {
        if (call.method != 'getHeads') return null;
        final ids = ((call.arguments as Map)['ids'] as List).cast<String>();
        asked.addAll(ids);
        return {for (final id in ids) id: _avifHead(moving: moving)};
      });
      final index = MediaIndexDatabase(NativeDatabase.memory());
      await tester.runAsync(
        () => index.upsertAll([
          for (final (id, type) in [('photo', 'image/jpeg'), ('other', mime)])
            MediaAssetsCompanion.insert(
              id: id,
              type: 1,
              width: const Value(40),
              height: const Value(30),
              mimeType: Value(type),
              sizeBytes: const Value(90000),
            ),
        ]),
      );
      final runner = _Runner();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            mediaIndexDatabaseProvider.overrideWithValue(index),
            taskRunnerProvider.overrideWith(() => runner),
            defaultFormatProvider.overrideWith(_JpegDefault.new),
            formatCapabilitiesProvider.overrideWithValue(
              const FormatCapabilities(
                supportsHeic: true,
                supportsHeif: true,
                supportsWebp: true,
              ),
            ),
          ],
          child: MaterialApp(
            theme: AppTheme.light,
            locale: const Locale('en'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: const CompressScreen(assetIds: ['photo', 'other']),
          ),
        ),
      );
      for (var i = 0; i < 10; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 100));
      }
      // Only the one a name cannot tell is opened.
      expect(asked, mime == 'image/gif' ? isEmpty : ['other']);

      await tester.tap(find.text('Advanced'));
      await tester.pump(const Duration(milliseconds: 400));
      final l = AppLocalizations.of(
        tester.element(find.byType(CompressScreen)),
      );
      await tester.tap(
        find
            .descendant(
              of: find.byType(HaynAdvancedSettingsCard),
              matching: find.byType(InkWell),
            )
            .first,
      );
      await tester.pump(const Duration(milliseconds: 600));
      Matcher shown(bool yes) => yes ? findsWidgets : findsNothing;
      expect(find.text('AVIF'), findsWidgets);
      expect(find.text('WebP'), findsWidgets);
      expect(find.text('JPEG'), shown(!moving));
      expect(find.text('PNG'), shown(!moving));
      expect(find.text('HEIC'), shown(!moving));
      await tester.tapAt(const Offset(400, 20));
      await tester.pump(const Duration(milliseconds: 600));

      // The user's default (JPEG) does not reach the batch either.
      await tester.tap(find.text(l.commonDone));
      await tester.pump();
      final task = runner.tasks.single as ImageCompressTask;
      expect(task.format, moving ? DefaultFormat.auto : DefaultFormat.jpeg);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 4));
      await tester.runAsync(index.close);
    });
  }

  testWidgets('a batch shown on its moving image reaches the real queue', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1206, 2622);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({});
    final first = img.Image(width: 12, height: 8)..frameDuration = 100;
    first.addFrame(img.Image(width: 12, height: 8)..frameDuration = 100);
    final folder = Directory.systemTemp.createTempSync('aud57-');
    addTearDown(() => folder.deleteSync(recursive: true));
    final file = File('${folder.path}/a.gif')
      ..writeAsBytesSync(img.encodeGif(first));
    messenger.setMockMethodCallHandler(
      photos,
      (call) async => switch (call.method) {
        'fetchEntityProperties' => {
          'id': 'a',
          'type': 1,
          'width': 12,
          'height': 8,
          'title': 'a.gif',
        },
        'getTitleAsync' => 'a.gif',
        'getFullFile' => file.path,
        _ => null,
      },
    );
    final index = MediaIndexDatabase(NativeDatabase.memory());
    final state = ProviderContainer(
      overrides: [mediaIndexDatabaseProvider.overrideWithValue(index)],
    );
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: state,
        child: MaterialApp(
          theme: AppTheme.light,
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => const CompressScreen(assetIds: ['a', 'b']),
                ),
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    for (var i = 0; i < 15; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.byType(AnimationComparison), findsOneWidget);
    final l = AppLocalizations.of(tester.element(find.byType(CompressScreen)));
    await tester.tap(find.text(l.commonDone));
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 200));
    }
    expect(find.byType(CompressScreen), findsNothing);
    expect(state.read(taskRunnerProvider), hasLength(1));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 200)),
    );
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 5));
    state.dispose();
    await tester.runAsync(index.close);
  });

  test('the AVIF strength survives a restart; older journals had none', () {
    final task = ImageCompressTask(
      assetIds: const ['a'],
      format: DefaultFormat.avif,
      quality: 80,
      keepMetadata: true,
      smallAvif: 2,
    )..startBatch();
    final data = (jsonDecode(jsonEncode(task.toJournal())) as Map)
        .cast<String, Object?>();
    expect(ImageCompressTask.fromJournal('x', data).smallAvif, 2);
    data.remove('smallAvif');
    expect(ImageCompressTask.fromJournal('x', data).smallAvif, 0);
  });
}
