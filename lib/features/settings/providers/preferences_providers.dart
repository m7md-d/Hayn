import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../../../core/capabilities/format_capabilities.dart';

// ─────────────────────────────────────────────────────────────────────────────
// Preference providers — persisted in SharedPreferences so user defaults and
// safety retention survive restarts.
// ─────────────────────────────────────────────────────────────────────────────

const _kDefaultFormatKey = 'default_format';
const _kDefaultQualityKey = 'default_quality';
const _kTrashRetentionKey = 'trash_retention_days';

// Image / video output format default. Technical names (AVIF, HEIC/HEIF,
// WebP, JPEG) are proper nouns. The `heic` enum value represents the HEIF
// container — labelled HEIC on Apple, HEIF on Android. "Auto" is localised
// upstream via AppLocalizations.formatAuto.
enum DefaultFormat {
  auto,
  avif,
  heic,
  webp,
  jpeg,
  // Lossless + alpha. The mandatory alpha-safe fallback in the format tree
  // (AVIF→HEIC→WebP→PNG) and a user-selectable target in the converter.
  png;

  /// Static name (Apple-flavoured). Use [labelFor] when you have the device
  /// capabilities so the HEIC/HEIF naming follows the platform.
  String get techName => switch (this) {
        DefaultFormat.auto => 'Auto',
        DefaultFormat.avif => 'AVIF',
        DefaultFormat.heic => 'HEIC',
        DefaultFormat.webp => 'WebP',
        DefaultFormat.jpeg => 'JPEG',
        DefaultFormat.png => 'PNG',
      };

  /// Display name swapped for platform: HEIC on Apple, HEIF elsewhere.
  /// Pass in the capabilities so this layer stays decoupled from Platform.
  static String labelFor(
    DefaultFormat f, {
    required bool supportsHeic,
    required bool supportsHeif,
  }) {
    if (f != DefaultFormat.heic) return f.techName;
    if (supportsHeic) return 'HEIC';
    if (supportsHeif) return 'HEIF';
    return 'HEIC';
  }

  /// Resolves the "Auto" choice using the priority chain:
  ///   AVIF (with hw)  →  HEIC / HEIF  →  WebP  →  JPEG.
  /// JPEG is the universal fallback when nothing else fits.
  static DefaultFormat resolveAuto(FormatCapabilities caps) {
    if (caps.supportsAvifHardware) return DefaultFormat.avif;
    if (caps.supportsHeic || caps.supportsHeif) return DefaultFormat.heic;
    if (caps.supportsWebp) return DefaultFormat.webp;
    return DefaultFormat.jpeg;
  }
}

class DefaultFormatNotifier extends Notifier<DefaultFormat> {
  bool _userModified = false;
  bool _disposed = false;

  @override
  DefaultFormat build() {
    _userModified = false;
    _disposed = false;
    ref.onDispose(() => _disposed = true);
    _loadFromPrefs();
    return DefaultFormat.auto;
  }

  Future<void> _loadFromPrefs() async {
    final prefs = await SharedPreferences.getInstance();
    if (_disposed || _userModified) return;
    final raw = prefs.getString(_kDefaultFormatKey);
    if (raw == null) return;
    for (final v in DefaultFormat.values) {
      if (v.name == raw) {
        state = v;
        return;
      }
    }
  }

  Future<void> setFormat(DefaultFormat format) async {
    _userModified = true;
    state = format;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kDefaultFormatKey, format.name);
  }
}

final defaultFormatProvider =
    NotifierProvider<DefaultFormatNotifier, DefaultFormat>(
  DefaultFormatNotifier.new,
);

// Quality / speed target.
enum DefaultQuality { lightning, balanced, highest }

class DefaultQualityNotifier extends Notifier<DefaultQuality> {
  bool _userModified = false;
  bool _disposed = false;

  @override
  DefaultQuality build() {
    _userModified = false;
    _disposed = false;
    ref.onDispose(() => _disposed = true);
    _loadFromPrefs();
    return DefaultQuality.balanced;
  }

  Future<void> _loadFromPrefs() async {
    final prefs = await SharedPreferences.getInstance();
    if (_disposed || _userModified) return;
    final raw = prefs.getString(_kDefaultQualityKey);
    if (raw == null) return;
    for (final v in DefaultQuality.values) {
      if (v.name == raw) {
        state = v;
        return;
      }
    }
  }

  Future<void> setQuality(DefaultQuality quality) async {
    _userModified = true;
    state = quality;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kDefaultQualityKey, quality.name);
  }
}

final defaultQualityProvider =
    NotifierProvider<DefaultQualityNotifier, DefaultQuality>(
  DefaultQualityNotifier.new,
);

/// The 0–100 quality each speed target maps to. Shared so every surface that
/// estimates or encodes (the selection chip AND the compress screen) reads the
/// SAME number — otherwise the two show contradicting savings.
int qualityIntFor(DefaultQuality q) => switch (q) {
      DefaultQuality.lightning => 50,
      DefaultQuality.balanced => 80,
      DefaultQuality.highest => 95,
    };

// Trash retention in days.
class TrashRetentionNotifier extends Notifier<int> {
  static const int defaultDays = 14;
  bool _userModified = false;
  bool _disposed = false;
  late Future<int> _loadFuture;

  @override
  int build() {
    _userModified = false;
    _disposed = false;
    ref.onDispose(() => _disposed = true);
    _loadFuture = _loadFromPrefs();
    return defaultDays;
  }

  Future<int> _loadFromPrefs() async {
    final prefs = await SharedPreferences.getInstance();
    if (_disposed) return defaultDays;
    if (_userModified) return state;
    final saved = prefs.getInt(_kTrashRetentionKey);
    if (saved != null && saved > 0) {
      state = saved;
    }
    return state;
  }

  /// Resolves to the persisted retention window (or the current user pick).
  /// Callers running the launch purge await this so a 30-day setting is not
  /// swept under the 14-day initial state before prefs hydrate.
  Future<int> ensureLoaded() async {
    await _loadFuture;
    return _disposed ? defaultDays : state;
  }

  Future<void> setRetention(int days) async {
    if (days <= 0) return;
    _userModified = true;
    state = days;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_kTrashRetentionKey, days);
  }
}

final trashRetentionProvider = NotifierProvider<TrashRetentionNotifier, int>(
  TrashRetentionNotifier.new,
);

class LargeVideoUpscalePreference extends AsyncNotifier<bool> {
  static const _key = 'allow_large_video_upscale';

  @override
  Future<bool> build() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_key) ?? false;
  }

  Future<void> setAllowed(bool allowed) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_key, allowed);
    state = AsyncData(allowed);
  }
}

final largeVideoUpscaleProvider =
    AsyncNotifierProvider<LargeVideoUpscalePreference, bool>(
      LargeVideoUpscalePreference.new,
    );
