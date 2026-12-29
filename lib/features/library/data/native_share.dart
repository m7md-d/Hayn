import 'package:flutter/services.dart';

// ─────────────────────────────────────────────────────────────────────────────
// NativeShare — hands files to the OS share sheet (iOS UIActivityViewController,
// Android chooser)
// via a platform channel. This is a user-initiated OS handoff, NOT a network
// call by the app (same spirit as url_launcher for maps) — nothing leaves the
// device unless the user picks a destination. No third-party package. False
// when no sheet could open, so the caller says so (AUD-05).
// ─────────────────────────────────────────────────────────────────────────────

abstract final class NativeShare {
  static const MethodChannel channel = MethodChannel('hayn/share');

  static Future<bool> shareFiles(List<String> paths) async {
    if (paths.isEmpty) return false;
    try {
      await channel.invokeMethod<void>('shareFiles', {'paths': paths});
      return true;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }
}
