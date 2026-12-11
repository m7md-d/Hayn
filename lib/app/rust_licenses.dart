import 'package:flutter/foundation.dart';

/// The licence page entries of the Rust crates and vendored C libraries in
/// DarkLib's native library, from tool/licenses/RUST-NOTICES.txt (written by
/// tool/licenses/rust_notices.py): one "@@@ name" line, then its text.
Iterable<LicenseEntry> rustLicenseEntries(String notices) sync* {
  for (final entry in notices.split(RegExp(r'^@@@ ', multiLine: true))) {
    final newline = entry.indexOf('\n');
    if (newline <= 0) continue;
    final text = entry.substring(newline + 1).trim();
    if (text.isEmpty) continue;
    yield LicenseEntryWithLineBreaks([
      entry.substring(0, newline).trim(),
    ], text);
  }
}
