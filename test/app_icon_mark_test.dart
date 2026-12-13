import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/features/about/presentation/app_icon_mark.dart';

// UI-53: About showed a stock sparkle icon instead of the app's own. It now
// shows the launcher icon on Android and the generated icon, by the app's
// theme, on iOS.

Future<void> pumpMark(WidgetTester tester, Brightness brightness) =>
    tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(brightness: brightness),
        home: const Scaffold(body: Center(child: AppIconMark())),
      ),
    );

String? shownAsset(WidgetTester tester) {
  final image = tester.widget<Image>(find.byType(Image)).image;
  return image is AssetImage ? image.assetName : null;
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      AppIconMark.channel,
      null,
    );
  });

  testWidgets('iOS shows the icon for the app theme, light and dark', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    await pumpMark(tester, Brightness.light);
    expect(shownAsset(tester), AppIconMark.lightAsset);
    await pumpMark(tester, Brightness.dark);
    await tester.pumpAndSettle();
    expect(shownAsset(tester), AppIconMark.darkAsset);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('Android shows the launcher icon, drawn at the screen density', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    // A 1x1 PNG.
    final png = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==',
    );
    final calls = <MethodCall>[];
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      AppIconMark.channel,
      (call) async {
        calls.add(call);
        return png;
      },
    );
    await pumpMark(tester, Brightness.dark);
    await tester.pump();
    final ratio = tester.view.devicePixelRatio;
    expect(calls.single.method, 'appIcon');
    expect(calls.single.arguments, {'size': (96 * ratio).round()});
    final image = tester.widget<Image>(find.byType(Image)).image;
    expect(image, isA<MemoryImage>());
    expect((image as MemoryImage).bytes, png);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('Android falls back to the generated icon when the call fails', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      AppIconMark.channel,
      (call) async => throw PlatformException(code: 'app_icon'),
    );
    await pumpMark(tester, Brightness.light);
    await tester.pump();
    expect(shownAsset(tester), AppIconMark.lightAsset);
    debugDefaultTargetPlatformOverride = null;
  });
}
