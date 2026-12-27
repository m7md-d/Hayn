import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/app/l10n/app_localizations.dart';
import 'package:hayn/app/theme/app_theme.dart';
import 'package:hayn/core/darklib/darklib.dart';
import 'package:hayn/features/image_ops/presentation/crop_screen.dart';
import 'package:hayn/features/library/presentation/asset_detail_screen.dart';
import 'package:hayn/shared/widgets/widgets.dart';
import 'package:hayn/features/library/presentation/providers/asset_entity_cache.dart';
import 'package:hayn/features/library/presentation/providers/library_provider.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:photo_manager/photo_manager.dart';

// The AVIF arsenal (tool/avif_arsenal.py) through the real viewer and crop
// screen, run by tool/test_avif_arsenal.sh. A sound file is shown; a damaged
// one is shown as far as it goes or says it could not be, never black without
// a word (IMG-55).
//
// The files are given from memory, as photos the library makes no thumbnail
// for: that is the path where the viewer depends on our own reading, and the
// phone's library is neither read nor written.

/// What only Android's own decoder could show, and Android 15's does not
/// (seen on the API 35 emulator; Android 17 shows them all).
const _notOnOldAndroid = {'libavif130_pq_yuv_unspecified_stream'};
bool _allowed(String name) =>
    Platform.isAndroid &&
    const bool.fromEnvironment('HAYN_OLD_ANDROID') &&
    _notOnOldAndroid.contains(name);

class _Library extends LibraryNotifier {
  _Library(this.id);
  final String id;

  @override
  LibraryState build() => LibraryState(
    entries: [LibraryEntry(id: id, type: AssetType.image)],
  );

  @override
  Future<void> init() async {}

  @override
  Future<void> loadMore() async {}
}

class _Asset extends AssetEntity {
  _Asset(String id, this.origin, {required super.width, required super.height})
    : super(id: id, typeInt: 1);

  /// Listed at its own size: iOS takes a file under the listed one for the
  /// small copy iCloud leaves, and asks Photos for the whole (AUD-11).
  static Future<_Asset> of(String id, Uint8List origin) async {
    final facts = await DarkLibCore.inspect(origin);
    final known = facts != null && facts.width > 0 && facts.height > 0;
    return _Asset(
      id,
      origin,
      width: known ? facts.width : 320,
      height: known ? facts.height : 240,
    );
  }

  final Uint8List origin;

  @override
  Future<Uint8List?> thumbnailDataWithSize(
    ThumbnailSize size, {
    ThumbnailFormat format = ThumbnailFormat.jpeg,
    int quality = 95,
    PMProgressHandler? progressHandler,
    int frame = 0,
    PMCancelToken? cancelToken,
  }) async => null;

  @override
  Future<Uint8List?> get originBytes async => origin;
}

/// tool/test_avif_arsenal.sh puts the bundle in Documents on iOS and serves
/// it on Android.
Future<Map<String, Object?>> _bundle() async {
  const server = String.fromEnvironment('HAYN_FIXTURES');
  final String text;
  if (server.isEmpty) {
    final dir = await getApplicationDocumentsDirectory();
    text = await File('${dir.path}/avif-arsenal.json').readAsString();
  } else {
    final client = HttpClient();
    final request = await client.getUrl(Uri.parse('$server/bundle.json'));
    text = await utf8.decodeStream(await request.close());
    client.close();
  }
  return jsonDecode(text) as Map<String, Object?>;
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('the viewer shows what is sound and is never silently black', (
    tester,
  ) async {
    expect(await DarkLibCore.ensureReady(), isTrue);
    final bundle = await _bundle();
    Map<String, String> files(String kind) =>
        (bundle[kind]! as Map).cast<String, String>();
    expect(files('sound').length, greaterThan(60));
    expect(files('damaged').length, greaterThan(60));

    _answerEditedNone(tester);

    final failures = <String>[];
    final allowed = <String>[];
    var shown = 0, refused = 0;
    for (final kind in ['sound', 'damaged']) {
      for (final MapEntry(key: name, :value) in files(kind).entries) {
        final seen = await _open(tester, name, base64Decode(value));
        expect(tester.takeException(), isNull, reason: name);
        switch (seen) {
          case _Seen.picture:
            shown++;
          case _Seen.refused when kind == 'damaged':
            refused++;
          case _Seen.refused when _allowed(name):
            allowed.add(name);
          case _:
            failures.add('$name ($kind): ${seen.name}');
        }
      }
    }
    await tester.pumpWidget(const SizedBox.shrink());
    debugPrint(
      'ARSENAL shown $shown, damaged refused $refused, '
      'this Android cannot: $allowed, failures: $failures',
    );
    expect(failures, isEmpty);
  }, timeout: const Timeout(Duration(minutes: 12)));

  testWidgets('the crop screen opens what is sound and refuses the damaged', (
    tester,
  ) async {
    final bundle = await _bundle();
    _answerEditedNone(tester);
    final failures = <String>[];
    final allowed = <String>[];
    var opened = 0, refused = 0;
    for (final kind in ['sound', 'damaged']) {
      final files = (bundle[kind]! as Map).cast<String, String>();
      for (final MapEntry(key: name, :value) in files.entries) {
        final bytes = base64Decode(value);
        final seen = await _crop(tester, name, bytes);
        expect(tester.takeException(), isNull, reason: name);
        final damaged = await DarkLibCore.avifDamaged(bytes) ?? false;
        switch ((kind, seen)) {
          case (_, _Seen.picture):
            opened++;
            // ImageIO would paint it black (IMG-55).
            if (damaged && Platform.isIOS) failures.add('$name: opened');
          case ('damaged', _Seen.refused):
            refused++;
          case ('sound', _Seen.refused) when _allowed(name):
            allowed.add(name);
          case _:
            failures.add('$name ($kind): ${seen.name}');
        }
      }
    }
    await tester.pumpWidget(const SizedBox.shrink());
    debugPrint(
      'ARSENAL crop opened $opened, refused $refused, '
      'this Android cannot: $allowed, failures: $failures',
    );
    expect(failures, isEmpty);
  }, timeout: const Timeout(Duration(minutes: 12)));
}

/// iOS asks Photos whether the asset was edited; these are not in Photos.
/// Every other call on this channel is the app's own decoder.
void _answerEditedNone(WidgetTester tester) {
  const channel = 'hayn/metadata';
  const codec = StandardMethodCodec();
  final messenger = tester.binding.defaultBinaryMessenger;
  messenger.setMockMessageHandler(channel, (data) async {
    if (codec.decodeMethodCall(data).method == 'readCurrentAssetBytes') {
      return codec.encodeSuccessEnvelope(null);
    }
    return messenger.delegate.send(channel, data);
  });
  addTearDown(() => messenger.setMockMessageHandler(channel, null));
}

/// Opens [bytes] in the crop screen: its Continue button comes on once the
/// picture is loaded.
Future<_Seen> _crop(WidgetTester tester, String name, Uint8List bytes) async {
  AssetEntityCache.put(name, await _Asset.of(name, bytes));
  await tester.pumpWidget(
    ProviderScope(
      key: UniqueKey(),
      child: MaterialApp(
        theme: AppTheme.light,
        locale: const Locale('ar'),
        supportedLocales: AppLocalizations.supportedLocales,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: CropScreen(assetId: name),
      ),
    ),
  );
  final message = AppLocalizations.of(
    tester.element(find.byType(CropScreen)),
  ).viewerUnshowable;
  try {
    final watch = Stopwatch()..start();
    while (watch.elapsed < const Duration(seconds: 10)) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 60)),
      );
      await tester.pump(const Duration(milliseconds: 60));
      if (find.text(message).evaluate().isNotEmpty) return _Seen.refused;
      final bar = tester.widget<HaynModalAppBar>(find.byType(HaynModalAppBar));
      if (bar.onDone != null) return _Seen.picture;
    }
    return _Seen.spinning;
  } finally {
    AssetEntityCache.clear();
  }
}

enum _Seen { picture, refused, black, spinning }

/// Opens [bytes] in the viewer and waits for a picture or the message.
Future<_Seen> _open(WidgetTester tester, String name, Uint8List bytes) async {
  AssetEntityCache.put(name, await _Asset.of(name, bytes));
  final page = GlobalKey();
  await tester.pumpWidget(
    ProviderScope(
      key: UniqueKey(),
      overrides: [libraryProvider.overrideWith(() => _Library(name))],
      child: MaterialApp(
        theme: AppTheme.light,
        locale: const Locale('ar'),
        supportedLocales: AppLocalizations.supportedLocales,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: RepaintBoundary(
          key: page,
          child: AssetDetailScreen(assetId: name),
        ),
      ),
    ),
  );
  final message = AppLocalizations.of(
    tester.element(find.byType(AssetDetailScreen)),
  ).viewerUnshowable;
  try {
    final watch = Stopwatch()..start();
    var last = _Seen.spinning;
    while (watch.elapsed < const Duration(seconds: 10)) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 60)),
      );
      await tester.pump(const Duration(milliseconds: 60));
      if (find.text(message).evaluate().isNotEmpty) return _Seen.refused;
      if (find.byType(CircularProgressIndicator).evaluate().isNotEmpty) {
        last = _Seen.spinning;
        continue;
      }
      if (await _brightest(page) > 20) return _Seen.picture;
      last = _Seen.black;
    }
    return last;
  } finally {
    AssetEntityCache.clear();
  }
}

/// The brightest channel across the middle of the screen, where there is
/// only the picture.
Future<int> _brightest(GlobalKey page) async {
  final boundary =
      page.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final image = await boundary.toImage(pixelRatio: .5);
  final data = (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!;
  final width = image.width, height = image.height;
  image.dispose();
  var most = 0;
  for (var y = height * 46 ~/ 100; y < height * 54 ~/ 100; y++) {
    for (var i = y * width * 4; i < (y + 1) * width * 4; i++) {
      if (i % 4 != 3 && data.getUint8(i) > most) most = data.getUint8(i);
    }
  }
  return most;
}
