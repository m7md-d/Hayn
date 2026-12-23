import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../app/haptics_gate.dart';
import '../../../app/l10n/app_localizations.dart';
import '../../../core/darklib/darklib.dart';

// ─────────────────────────────────────────────────────────────────────────────
// Advanced settings (SET-01): the viewer's tools for each kind of asset (which
// show, in what order, and how many cells the bar has), compressing photos
// down to quality 1, the time and size of AVIF, and haptics. Read before the
// first frame (main.dart) so the bar never changes under the user once the app is up.
// ─────────────────────────────────────────────────────────────────────────────

/// What the viewer shows: its tools differ for each.
enum ViewerKind { photo, video, animated }

enum ViewerTool {
  compress,
  crop,
  strip,
  upscale,
  still,
  trim,
  cropVideo,
  compressVideo,
  removeAudio,
  upscaleVideo,
  animate,
  separateMusic,
}

/// Each kind's tools in the order the app ships them.
const defaultViewerTools = <ViewerKind, List<ViewerTool>>{
  ViewerKind.photo: [
    ViewerTool.compress,
    ViewerTool.crop,
    ViewerTool.strip,
    ViewerTool.upscale,
  ],
  ViewerKind.video: [
    ViewerTool.trim,
    ViewerTool.cropVideo,
    ViewerTool.compressVideo,
    ViewerTool.removeAudio,
    ViewerTool.upscaleVideo,
    ViewerTool.still,
    ViewerTool.animate,
    ViewerTool.separateMusic,
  ],
  ViewerKind.animated: [
    ViewerTool.compress,
    ViewerTool.crop,
    ViewerTool.strip,
    ViewerTool.still,
  ],
};

IconData viewerToolIcon(ViewerTool tool) => switch (tool) {
  ViewerTool.compress || ViewerTool.compressVideo => Icons.compress_rounded,
  ViewerTool.crop || ViewerTool.cropVideo => Icons.crop_rounded,
  ViewerTool.strip => Icons.auto_fix_high_rounded,
  ViewerTool.upscale || ViewerTool.upscaleVideo => Icons.high_quality_outlined,
  ViewerTool.still => Icons.photo_outlined,
  ViewerTool.trim => Icons.content_cut_rounded,
  ViewerTool.removeAudio => Icons.volume_off_rounded,
  ViewerTool.animate => Icons.gif_box_outlined,
  ViewerTool.separateMusic => Icons.music_off_rounded,
};

String viewerToolLabel(ViewerTool tool, AppLocalizations l) => switch (tool) {
  ViewerTool.compress => l.toolCompress,
  ViewerTool.compressVideo => l.toolCompressVideo,
  ViewerTool.crop => l.toolCrop,
  ViewerTool.cropVideo => l.toolCropVideo,
  ViewerTool.strip => l.toolStripMetadata,
  ViewerTool.upscale => l.toolUpscale,
  ViewerTool.upscaleVideo => l.toolUpscaleVideo,
  ViewerTool.still => l.stillExtract,
  ViewerTool.trim => l.toolTrim,
  ViewerTool.removeAudio => l.toolRemoveAudio,
  ViewerTool.animate => l.toolAnimateFromVideo,
  ViewerTool.separateMusic => l.toolSeparateMusic,
};

/// One kind's tools: all of them in the user's order, and the hidden ones.
@immutable
class ViewerToolOrder {
  const ViewerToolOrder({required this.order, this.hidden = const {}});

  final List<ViewerTool> order;
  final Set<ViewerTool> hidden;

  List<ViewerTool> get shown => [
    for (final tool in order)
      if (!hidden.contains(tool)) tool,
  ];

  /// [tool] swapped with the shown tool [step] places from it.
  ViewerToolOrder move(ViewerTool tool, int step) {
    final visible = shown;
    final at = visible.indexOf(tool);
    final to = at + step;
    if (at < 0 || to < 0 || to >= visible.length) return this;
    final next = [...order];
    final a = next.indexOf(tool), b = next.indexOf(visible[to]);
    next[a] = visible[to];
    next[b] = tool;
    return ViewerToolOrder(order: next, hidden: hidden);
  }

  /// The last shown tool stays: an empty bar has nothing to open.
  ViewerToolOrder hide(ViewerTool tool) => shown.length <= 1
      ? this
      : ViewerToolOrder(order: order, hidden: {...hidden, tool});

  ViewerToolOrder show(ViewerTool tool) =>
      ViewerToolOrder(order: order, hidden: {...hidden}..remove(tool));

  Map<String, Object> toJson() => {
    'order': [for (final t in order) t.name],
    'hidden': [for (final t in hidden) t.name],
  };

  /// Saved names over [defaults]: names it no longer knows are dropped, and
  /// tools added since are kept, shown, at the end.
  static ViewerToolOrder fromJson(Object? json, List<ViewerTool> defaults) {
    if (json is! Map) return ViewerToolOrder(order: defaults);
    List<ViewerTool> names(Object? list) => [
      if (list is List)
        for (final name in list)
          for (final tool in defaults)
            if (tool.name == name) tool,
    ];
    final order = names(json['order']).toSet().toList();
    for (final tool in defaults) {
      if (!order.contains(tool)) order.add(tool);
    }
    final hidden = names(json['hidden']).toSet();
    if (hidden.length >= order.length) hidden.clear();
    return ViewerToolOrder(order: order, hidden: hidden);
  }

  @override
  bool operator ==(Object other) =>
      other is ViewerToolOrder &&
      listEquals(order, other.order) &&
      setEquals(hidden, other.hidden);

  @override
  int get hashCode => Object.hash(Object.hashAll(order), hidden.length);
}

@immutable
class AdvancedSettings {
  const AdvancedSettings({
    this.barSlots = 4,
    this.tools = const {},
    this.lowQuality = false,
    this.smallDimensions = false,
    this.largeUpscale = false,
    this.photoModelVideo = false,
    this.smallAvif = 0,
    this.stillAvif = 1,
    this.haptics = true,
  });

  /// The viewer bar's cells: 4 or 5.
  final int barSlots;

  /// Kinds the user has arranged; the others keep [defaultViewerTools].
  final Map<ViewerKind, ViewerToolOrder> tools;

  /// The compress slider starts at 1 instead of 30.
  final bool lowQuality;

  /// The compress dimensions slider starts at 1% instead of 10% (IMG-78).
  final bool smallDimensions;

  /// Photos above `upscaleMaxPixels` can be upscaled (IMG-75).
  final bool largeUpscale;

  /// Videos are upscaled by the photos' model (VID-59).
  final bool photoModelVideo;

  /// Animated AVIF: 0 to 2, each step slower into a smaller file (ANIM-20).
  final int smallAvif;

  /// Still AVIF: 0 to 2, each step slower into a smaller file (IMG-74).
  final int stillAvif;
  final bool haptics;

  static const slotChoices = [4, 5];

  ViewerToolOrder toolsFor(ViewerKind kind) =>
      tools[kind] ?? ViewerToolOrder(order: defaultViewerTools[kind]!);

  AdvancedSettings copyWith({
    int? barSlots,
    Map<ViewerKind, ViewerToolOrder>? tools,
    bool? lowQuality,
    bool? smallDimensions,
    bool? largeUpscale,
    bool? photoModelVideo,
    int? smallAvif,
    int? stillAvif,
    bool? haptics,
  }) => AdvancedSettings(
    barSlots: barSlots ?? this.barSlots,
    tools: tools ?? this.tools,
    lowQuality: lowQuality ?? this.lowQuality,
    smallDimensions: smallDimensions ?? this.smallDimensions,
    largeUpscale: largeUpscale ?? this.largeUpscale,
    photoModelVideo: photoModelVideo ?? this.photoModelVideo,
    smallAvif: smallAvif ?? this.smallAvif,
    stillAvif: stillAvif ?? this.stillAvif,
    haptics: haptics ?? this.haptics,
  );

  static const _key = 'advanced_settings';

  String encode() => jsonEncode({
    'barSlots': barSlots,
    'tools': {
      for (final MapEntry(:key, :value) in tools.entries)
        key.name: value.toJson(),
    },
    'lowQuality': lowQuality,
    'smallDimensions': smallDimensions,
    'largeUpscale': largeUpscale,
    'photoModelVideo': photoModelVideo,
    'smallAvif': smallAvif,
    'stillAvif': stillAvif,
    'haptics': haptics,
  });

  static int _level(Object? saved, int usual) =>
      saved is int && saved >= 0 && saved <= 2 ? saved : usual;

  /// A broken or missing value reads as the defaults.
  static AdvancedSettings decode(String? raw) {
    if (raw == null) return const AdvancedSettings();
    final Object? json;
    try {
      json = jsonDecode(raw);
    } on FormatException {
      return const AdvancedSettings();
    }
    if (json is! Map) return const AdvancedSettings();
    final slots = json['barSlots'];
    final saved = json['tools'];
    return AdvancedSettings(
      barSlots: slotChoices.contains(slots) ? slots as int : 4,
      tools: {
        if (saved is Map)
          for (final kind in ViewerKind.values)
            if (saved.containsKey(kind.name))
              kind: ViewerToolOrder.fromJson(
                saved[kind.name],
                defaultViewerTools[kind]!,
              ),
      },
      lowQuality: json['lowQuality'] == true,
      smallDimensions: json['smallDimensions'] == true,
      largeUpscale: json['largeUpscale'] == true,
      photoModelVideo: json['photoModelVideo'] == true,
      smallAvif: _level(json['smallAvif'], 0),
      stillAvif: _level(json['stillAvif'], 1),
      haptics: json['haptics'] != false,
    );
  }

  static Future<AdvancedSettings> load() async =>
      decode((await SharedPreferences.getInstance()).getString(_key));
}

class AdvancedSettingsNotifier extends Notifier<AdvancedSettings> {
  AdvancedSettingsNotifier({this.initial = const AdvancedSettings()});

  final AdvancedSettings initial;

  @override
  AdvancedSettings build() {
    HapticsGate.enabled = initial.haptics;
    DarkLibCore.stillAvif = initial.stillAvif;
    return initial;
  }

  Future<void> _save(AdvancedSettings next) async {
    state = next;
    HapticsGate.enabled = next.haptics;
    DarkLibCore.stillAvif = next.stillAvif;
    await (await SharedPreferences.getInstance()).setString(
      AdvancedSettings._key,
      next.encode(),
    );
  }

  Future<void> setBarSlots(int slots) => _save(state.copyWith(barSlots: slots));

  Future<void> setTools(ViewerKind kind, ViewerToolOrder tools) =>
      _save(state.copyWith(tools: {...state.tools, kind: tools}));

  /// Back to the shipped tools and cell count.
  Future<void> resetTools() => _save(
    AdvancedSettings(
      lowQuality: state.lowQuality,
      smallDimensions: state.smallDimensions,
      largeUpscale: state.largeUpscale,
      photoModelVideo: state.photoModelVideo,
      smallAvif: state.smallAvif,
      stillAvif: state.stillAvif,
      haptics: state.haptics,
    ),
  );

  Future<void> setLowQuality(bool on) => _save(state.copyWith(lowQuality: on));

  Future<void> setSmallDimensions(bool on) =>
      _save(state.copyWith(smallDimensions: on));

  Future<void> setLargeUpscale(bool on) =>
      _save(state.copyWith(largeUpscale: on));

  Future<void> setPhotoModelVideo(bool on) =>
      _save(state.copyWith(photoModelVideo: on));

  Future<void> setSmallAvif(int level) =>
      _save(state.copyWith(smallAvif: level));

  Future<void> setStillAvif(int level) =>
      _save(state.copyWith(stillAvif: level));

  Future<void> setHaptics(bool on) => _save(state.copyWith(haptics: on));
}

final advancedSettingsProvider =
    NotifierProvider<AdvancedSettingsNotifier, AdvancedSettings>(
      AdvancedSettingsNotifier.new,
    );
