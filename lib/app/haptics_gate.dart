import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

// ─────────────────────────────────────────────────────────────────────────────
// Haptics off (SET-01). Every vibration — the app's HapticFeedback calls and
// Flutter's own widgets — reaches the platform as a `HapticFeedback.*` call
// on the `flutter/platform` channel, so the binding's messenger drops those
// when the user turned haptics off, and the call still completes.
// ─────────────────────────────────────────────────────────────────────────────

abstract final class HapticsGate {
  /// Set from the advanced settings before the first frame.
  static bool enabled = true;

  /// Whether [message] on [channel] is a vibration to drop now.
  static bool drops(String channel, ByteData? message) {
    if (enabled || message == null || channel != SystemChannels.platform.name) {
      return false;
    }
    try {
      return SystemChannels.platform.codec
          .decodeMethodCall(message)
          .method
          .startsWith('HapticFeedback.');
    } on Object {
      return false;
    }
  }
}

/// The app's binding: Flutter's, with [HapticsGate] in front of the platform.
class HaynBinding extends WidgetsFlutterBinding {
  HaynBinding._();

  /// Call first in `main`, in place of `WidgetsFlutterBinding.ensureInitialized`.
  static WidgetsBinding ensureInitialized() {
    HaynBinding._();
    return WidgetsBinding.instance;
  }

  @override
  BinaryMessenger createBinaryMessenger() =>
      _GatedMessenger(super.createBinaryMessenger());
}

class _GatedMessenger implements BinaryMessenger {
  _GatedMessenger(this._inner);

  final BinaryMessenger _inner;

  @override
  Future<ByteData?>? send(String channel, ByteData? message) =>
      HapticsGate.drops(channel, message)
      ? Future.value(SystemChannels.platform.codec.encodeSuccessEnvelope(null))
      : _inner.send(channel, message);

  @override
  Future<void> handlePlatformMessage(
    String channel,
    ByteData? data,
    PlatformMessageResponseCallback? callback,
  ) => _inner.handlePlatformMessage(channel, data, callback);

  @override
  void setMessageHandler(String channel, MessageHandler? handler) =>
      _inner.setMessageHandler(channel, handler);
}
