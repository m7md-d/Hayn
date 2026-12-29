import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

// App Store Connect rejects an upload whose binary calls a required-reason
// API (ITMS-91053) without the app's privacy manifest declaring it. These
// checks read the iOS project files, so they run without Xcode.
void main() {
  test('privacy manifest is a Runner resource and covers what Swift calls', () {
    final manifest = File('ios/Runner/PrivacyInfo.xcprivacy');
    expect(manifest.existsSync(), isTrue);
    final project = File(
      'ios/Runner.xcodeproj/project.pbxproj',
    ).readAsStringSync();
    expect(project, contains('/* PrivacyInfo.xcprivacy in Resources */,'));

    final swift = Directory('ios/Runner')
        .listSync()
        .whereType<File>()
        .where((f) => f.path.endsWith('.swift'))
        .map((f) => f.readAsStringSync())
        .join();
    for (final (api, category) in [
      ('systemUptime', 'SystemBootTime'),
      ('volumeAvailableCapacity', 'DiskSpace'), // AUD-67
    ]) {
      if (!swift.contains(api)) continue;
      expect(
        manifest.readAsStringSync(),
        contains('NSPrivacyAccessedAPICategory$category<'),
        reason: api,
      );
    }
  });

  test('Info.plist declares no encryption and both languages', () {
    final plist = File('ios/Runner/Info.plist').readAsStringSync();
    expect(
      plist,
      matches(RegExp(r'<key>ITSAppUsesNonExemptEncryption</key>\s*<false/>')),
    );
    expect(
      plist,
      matches(
        RegExp(
          r'<key>CFBundleLocalizations</key>\s*<array>\s*'
          r'<string>ar</string>\s*<string>en</string>\s*</array>',
        ),
      ),
    );
  });

  // STORE-05: the permission texts per language are Runner resources (else
  // iOS shows the English Info.plist text in Arabic), with both keys.
  test('every permission text is localised and in the Runner target', () {
    final project = File(
      'ios/Runner.xcodeproj/project.pbxproj',
    ).readAsStringSync();
    expect(project, contains('/* InfoPlist.strings in Resources */,'));
    expect(project, contains('path = ar.lproj/InfoPlist.strings;'));
    expect(project, contains('path = en.lproj/InfoPlist.strings;'));
    expect(project, matches(RegExp(r'knownRegions = \([^)]*\bar,')));

    const keys = [
      'NSPhotoLibraryUsageDescription',
      'NSPhotoLibraryAddUsageDescription',
      // STORE-09: never shown, but FFmpeg's libavdevice references AVCapture
      // and App Store Connect rejects the upload without it (90683).
      'NSCameraUsageDescription',
    ];
    final plist = File('ios/Runner/Info.plist').readAsStringSync();
    for (final lang in ['ar', 'en']) {
      final strings = File(
        'ios/Runner/$lang.lproj/InfoPlist.strings',
      ).readAsStringSync();
      for (final key in keys) {
        expect(strings, contains('"$key" = "'), reason: '$lang $key');
        expect(plist, contains('<key>$key</key>'));
      }
    }
  });
}
