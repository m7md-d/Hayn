import 'dart:io';
import 'dart:typed_data';
import 'package:exif/exif.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show HapticFeedback;
import 'package:intl/intl.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:url_launcher/url_launcher.dart';
import '../../../../app/l10n/app_localizations.dart';
import '../../../../app/theme/app_theme_extension.dart';
import '../../../../app/theme/design_tokens.dart';
import '../../../../data/index/media_size_channel.dart';
import '../../../../features/image_ops/data/native_image_info.dart';
import '../../../../shared/file_size.dart';
import '../../../../shared/widgets/widgets.dart';
import '../../data/native_video_probe.dart';
import '../../../image_ops/data/current_asset_bytes.dart';

// ─────────────────────────────────────────────────────────────────────────────
// AssetMetadataSheet — read-only details shown from the (i) action in the Asset
// Detail app bar.
//
// Two tiers, basics first then "the nerdy bits" further down (the user scrolls
// to them): a clean header section everyone cares about (format, dimensions,
// size, duration, location) and a Technical section for stills (resolution in
// MP + the camera/lens/exposure pulled from EXIF). The media KIND (photo/video)
// is intentionally NOT a row — the header icon already says it.
// ─────────────────────────────────────────────────────────────────────────────

class AssetMetadataSheet extends StatefulWidget {
  const AssetMetadataSheet({required this.asset, super.key});
  final AssetEntity asset;

  @override
  State<AssetMetadataSheet> createState() => _AssetMetadataSheetState();
}

class _AssetMetadataSheetState extends State<AssetMetadataSheet> {
  // Basics (name, size) arrive fast and show at once; the slow facts (the
  // photo's bytes for EXIF and the ImageIO probe, or the video probe) fill in
  // later and never hold the basics back (UI-61). A failing step is logged
  // and leaves the rest of the sheet as it is (UI-63).
  String? _title;
  bool _titleDone = false;
  int? _size;
  _Exif? _exif;
  NativeImageInfo? _imageInfo;
  VideoProbeInfo? _video;
  bool _detailsDone = false;

  @override
  void initState() {
    super.initState();
    _title = widget.asset.title;
    _loadTitle();
    _loadSize();
    _loadDetails();
  }

  void _update(VoidCallback change) {
    if (mounted) setState(change);
  }

  static void _logFailure(String step, Object error) =>
      debugPrint('AssetMetadataSheet: $step failed (${error.runtimeType})');

  Future<void> _loadTitle() async {
    try {
      final title = await widget.asset.titleAsync;
      if (title.isNotEmpty) _update(() => _title = title);
    } catch (e) {
      _logFailure('title', e);
    }
    _update(() => _titleDone = true);
  }

  // The size the library lists: the original's, also for a photo edited in
  // Photos (IMG-51), so the sheet and the grid agree (UI-62).
  Future<void> _loadSize() async {
    final asset = widget.asset;
    int? size;
    try {
      size = (await MediaSizeChannel.getSizes([asset.id]))[asset.id];
      if (size == null && asset.type != AssetType.image) {
        final file = await asset.file;
        if (file != null && await file.exists()) size = await file.length();
      }
    } catch (e) {
      _logFailure('size', e);
    }
    if (size != null) _update(() => _size = size);
  }

  Future<void> _loadDetails() async {
    final asset = widget.asset;
    try {
      if (asset.type == AssetType.image) {
        // The photo as shown now (edits included): its bit depth, HDR and
        // alpha are what the viewer displays.
        final bytes = await CurrentAssetBytes.read(asset);
        if (bytes != null) {
          // No library size (a platform without the index channel): the
          // bytes are the file.
          if (_size == null) _update(() => _size = bytes.length);
          final exif = await _readExifBytes(bytes);
          final info = await NativeImageProbe.probe(bytes);
          _update(() {
            _exif = exif;
            _imageInfo = info;
          });
        }
      } else if (asset.type == AssetType.video) {
        final video = await NativeVideoProbe.probe(asset.id);
        _update(() => _video = video);
      }
    } catch (e) {
      _logFailure('details', e);
    }
    _update(() => _detailsDone = true);
  }

  Future<_Exif?> _readExifBytes(Uint8List bytes) async {
    try {
      final tags = await readExifFromBytes(bytes);
      if (tags.isEmpty) return null;

      Ratio? ratio(String key) {
        final v = tags[key]?.values.toList();
        if (v != null && v.isNotEmpty && v.first is Ratio) {
          return v.first as Ratio;
        }
        return null;
      }

      final make = tags['Image Make']?.printable.trim();
      final model = tags['Image Model']?.printable.trim();
      final camera = [
        make,
        model,
      ].where((s) => s != null && s.isNotEmpty).join(' ').trim();

      // Exposure line: ƒ2.8 · 1/120s · 26mm — only the parts that exist.
      final parts = <String>[];
      final fnum = ratio('EXIF FNumber')?.toDouble();
      if (fnum != null && fnum > 0) parts.add('ƒ${_trim(fnum)}');
      final shutter = tags['EXIF ExposureTime']?.printable.trim();
      if (shutter != null && shutter.isNotEmpty) parts.add('${shutter}s');
      final focal = ratio('EXIF FocalLength')?.toDouble();
      if (focal != null && focal > 0) parts.add('${focal.round()}mm');

      return _Exif(
        camera: camera.isEmpty ? null : camera,
        lens: tags['EXIF LensModel']?.printable.trim(),
        exposure: parts.isEmpty ? null : parts.join(' · '),
        iso: tags['EXIF ISOSpeedRatings']?.printable.trim(),
      );
    } catch (_) {
      return null;
    }
  }

  // Hand off to the device's maps app at the photo's coordinates. This is a
  // user-initiated OS handoff (the app makes no network call itself); the maps
  // app is local. iOS opens Apple Maps; Android uses the geo: scheme.
  Future<void> _openMaps(double lat, double lng) async {
    final uri = Platform.isIOS
        ? Uri.parse('https://maps.apple.com/?ll=$lat,$lng&q=$lat,$lng')
        : Uri.parse('geo:$lat,$lng?q=$lat,$lng');
    try {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (_) {
      // No maps handler / not permitted — silently ignore.
    }
  }

  @override
  Widget build(BuildContext context) {
    final hc = context.hc;
    final l = AppLocalizations.of(context);
    final asset = widget.asset;
    final isVideo = asset.type == AssetType.video;
    final mp = (asset.width * asset.height) / 1e6;

    final exif = _exif;
    final lat = asset.latitude;
    final lng = asset.longitude;
    final hasLocation = lat != null && lng != null && !(lat == 0 && lng == 0);
    final video = _video;
    final imageInfo = _imageInfo;

    // Bit rate (video) from size and the probed duration (frames / fps).
    // photo_manager's duration is whole seconds, which overstated it
    // (UI-59); without the probe no rate is shown rather than a wrong one.
    String? bitrate;
    final size = _size;
    if (video != null && video.fps > 0 && video.frames > 0 && size != null) {
      final seconds = video.frames / video.fps;
      final mbps = (size * 8) / seconds / 1e6;
      bitrate = '${mbps.toStringAsFixed(mbps >= 10 ? 0 : 1)} Mbps';
    }

    // Technical section: resolution + EXIF (stills) or codec/fps/bitrate
    // (video).
    final technical = <Widget>[
      if (!isVideo && mp >= 0.1)
        _MetaRow(
          icon: Icons.high_quality_outlined,
          label: l.metaMegapixels,
          value: _ltr('${_trim(mp)} MP'),
        ),
      if (imageInfo != null && imageInfo.bitDepth > 0)
        _MetaRow(
          icon: Icons.tonality_rounded,
          label: l.metaBitDepth,
          value: l.bitDepthBits(imageInfo.bitDepth),
        ),
      if (imageInfo != null)
        _MetaRow(
          icon: Icons.hdr_on_rounded,
          label: l.metaDynamicRange,
          value: imageInfo.isHdr ? 'HDR' : 'SDR',
        ),
      if (imageInfo != null)
        _MetaRow(
          icon: Icons.texture_rounded,
          label: l.metaTransparency,
          value: imageInfo.hasAlpha ? l.commonYes : l.commonNo,
        ),
      if (video != null && video.codec.isNotEmpty)
        _MetaRow(
          icon: Icons.memory_rounded,
          label: l.metaCodec,
          value: video.codec,
        ),
      if (video != null && video.fps > 0)
        _MetaRow(
          icon: Icons.speed_rounded,
          label: l.metaFrameRate,
          value: _ltr('${_trim(video.fps)} fps'),
        ),
      if (video != null && video.frames > 0)
        _MetaRow(
          icon: Icons.filter_none_rounded,
          label: l.metaFrames,
          value: '${video.frames}',
        ),
      if (bitrate != null)
        _MetaRow(
          icon: Icons.data_usage_rounded,
          label: l.metaBitrate,
          value: _ltr(bitrate),
        ),
      if (exif?.camera != null)
        _MetaRow(
          icon: Icons.photo_camera_outlined,
          label: l.metaCamera,
          value: exif!.camera!,
        ),
      if (exif?.lens != null && exif!.lens!.isNotEmpty)
        _MetaRow(
          icon: Icons.center_focus_weak_outlined,
          label: l.metaLens,
          value: exif.lens!,
        ),
      if (exif?.exposure != null)
        _MetaRow(
          icon: Icons.shutter_speed_outlined,
          label: l.metaExposure,
          value: _ltr(exif!.exposure!),
        ),
      if (exif?.iso != null && exif!.iso!.isNotEmpty)
        _MetaRow(icon: Icons.iso_outlined, label: l.metaIso, value: exif.iso!),
    ];

    // The list runs to the sheet's bottom edge; the home-bar inset is
    // padding inside it, so nothing scrolls under a dead strip (UI-57).
    return SingleChildScrollView(
      padding: EdgeInsets.only(
        bottom: AppSpacing.md + MediaQuery.paddingOf(context).bottom,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          HaynSheetHeader(
            alignLeft: true,
            // Android reports a missing name as '', not null.
            // Android reports a missing name as '', not null; the
            // id stands in only once the lookup has ended.
            title: (_title ?? '').isEmpty
                ? (_titleDone ? asset.id : '')
                : _title!,
            subtitle: _formatDate(
              asset.createDateTime,
              Localizations.localeOf(context).languageCode,
            ),
          ),

          // ── Basics ───────────────────────────────────────────────
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: AppSpacing.md),
            child: HaynListSection(
              children: [
                if (_formatLabel(_title) case final format?)
                  _MetaRow(
                    icon: Icons.image_outlined,
                    label: l.metaFormat,
                    value: format,
                  ),
                _MetaRow(
                  icon: Icons.aspect_ratio_rounded,
                  label: l.metaDimensions,
                  value: _ltr(
                    '${asset.orientatedWidth} × ${asset.orientatedHeight}',
                  ),
                ),
                if (size != null)
                  _MetaRow(
                    icon: Icons.sd_storage_outlined,
                    label: l.metaSize,
                    value: formatFileSize(size),
                  ),
                if (isVideo)
                  _MetaRow(
                    icon: Icons.schedule_rounded,
                    label: l.metaDuration,
                    value: _ltr(_formatDuration(asset.videoDuration)),
                  ),
                if (hasLocation)
                  _MetaRow(
                    icon: Icons.location_on_outlined,
                    label: l.metaLocation,
                    value: _ltr(
                      '${lat.toStringAsFixed(4)}, ${lng.toStringAsFixed(4)}',
                    ),
                    onTap: () => _openMaps(lat, lng),
                  ),
              ],
            ),
          ),

          // ── Technical (nerdy bits, scrolled to) ──────────────────
          if (technical.isNotEmpty) ...[
            Padding(
              padding: const EdgeInsets.fromLTRB(
                AppSpacing.md,
                AppSpacing.md,
                AppSpacing.md,
                AppSpacing.s2,
              ),
              child: Text(
                l.metaTechnical,
                style: Theme.of(
                  context,
                ).textTheme.labelMedium?.copyWith(color: hc.text3),
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: AppSpacing.md),
              child: HaynListSection(children: technical),
            ),
          ],

          if (!_detailsDone)
            Padding(
              padding: const EdgeInsets.all(AppSpacing.md),
              child: Center(
                child: SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: hc.accent,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  // ── Formatters ──────────────────────────────────────────────────────────

  /// Uppercased extension of the original's name (HEIC, JPG, MOV…): the
  /// file the library lists, like the size beside it (UI-62).
  static String? _formatLabel(String? title) {
    final name = title ?? '';
    final dot = name.lastIndexOf('.');
    if (dot >= 0 && dot < name.length - 1) {
      return name.substring(dot + 1).toUpperCase();
    }
    return null;
  }

  /// Trim a double to at most one decimal, dropping a trailing ".0".
  static String _trim(double v) {
    final s = v.toStringAsFixed(1);
    return s.endsWith('.0') ? s.substring(0, s.length - 2) : s;
  }

  static String _formatDate(DateTime d, String locale) {
    return DateFormat.yMMMd(locale).add_Hm().format(d);
  }

  static String _formatDuration(Duration d) {
    final m = d.inMinutes;
    final s = (d.inSeconds % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  /// A Latin value (numbers, units, "720 × 1280") kept left to right inside
  /// an RTL row, so Arabic does not reorder it (UI-54, UI-58).
  static String _ltr(String v) => '\u2066$v\u2069';
}

class _Exif {
  const _Exif({this.camera, this.lens, this.exposure, this.iso});
  final String? camera;
  final String? lens;
  final String? exposure;
  final String? iso;
}

class _MetaRow extends StatelessWidget {
  const _MetaRow({
    required this.icon,
    required this.label,
    required this.value,
    this.onTap,
  });

  final IconData icon;
  final String label;
  final String value;

  /// When set the row is tappable (e.g. location → maps) and shows an accent
  /// value + a chevron.
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final hc = context.hc;
    final theme = Theme.of(context);
    final tappable = onTap != null;
    final row = Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.md,
        vertical: AppSpacing.s3,
      ),
      child: Row(
        children: [
          Icon(icon, size: 18, color: tappable ? hc.accent : hc.text2),
          const SizedBox(width: AppSpacing.s3),
          Text(label, style: theme.textTheme.bodyMedium),
          const SizedBox(width: AppSpacing.md),
          Expanded(
            child: Text(
              value,
              textAlign: TextAlign.end,
              overflow: TextOverflow.ellipsis,
              maxLines: 2,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: tappable ? hc.accent : hc.text2,
                fontWeight: tappable ? FontWeight.w600 : null,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ),
          if (tappable) ...[
            const SizedBox(width: 2),
            Icon(Icons.chevron_right_rounded, size: 18, color: hc.accent),
          ],
        ],
      ),
    );
    if (!tappable) return row;
    return InkWell(
      onTap: () {
        HapticFeedback.selectionClick();
        onTap!();
      },
      child: row,
    );
  }
}
