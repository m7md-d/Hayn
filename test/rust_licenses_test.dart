import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/app/rust_licenses.dart';

// The app's licence page carries the notices of the Rust crates and C
// libraries linked into DarkLib (MIT/BSD/Apache require it in the app).
void main() {
  final notices = File('tool/licenses/RUST-NOTICES.txt').readAsStringSync();

  test('every crate entry has a name and its licence text', () {
    final entries = rustLicenseEntries(notices).toList();
    expect(entries.length, notices.split('\n@@@ ').length);
    for (final e in entries) {
      expect(e.packages.single, isNotEmpty);
      expect(
        e.paragraphs.map((p) => p.text).join(),
        anyOf(
          contains('Permission'),
          contains('Redistribution'),
          contains('Apache License'),
        ),
      );
    }
  });

  test('the vendored C libraries and the bridge are named', () {
    final byName = {
      for (final e in rustLicenseEntries(notices))
        e.packages.single: e.paragraphs.map((p) => p.text).join('\n'),
    };
    // libjpeg-turbo's IJG notice, libwebp's, dav1d's (through rav1d).
    expect(byName['mozjpeg-sys'], contains('Independent JPEG Group'));
    expect(byName['libwebp-sys'], contains('Google'));
    expect(byName['rav1d'], isNotNull);
    expect(byName['flutter_rust_bridge'], contains('fzyzcjy'));
    expect(byName.keys, isNot(contains('darklib')));
  });

  test('the notices are an asset of the app', () {
    expect(
      File('pubspec.yaml').readAsStringSync(),
      contains('- tool/licenses/RUST-NOTICES.txt'),
    );
  });
}
