import 'dart:async';
import 'dart:io' show Platform;
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_avif/flutter_avif.dart' show AvifImage;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:photo_manager/photo_manager.dart';
import '../../animated/data/image_sequence.dart';
import '../../animated/data/photo_animation.dart' show PhotoFormat;
import '../../animated/presentation/animation_comparison.dart';
import '../../animated/presentation/compress_animation_screen.dart';
import '../../../app/l10n/app_localizations.dart';
import '../../../app/theme/app_theme_extension.dart';
import '../../../app/theme/design_tokens.dart';
import '../../../app/theme/motion.dart';
import '../../../core/capabilities/format_capabilities.dart';
import '../../../core/darklib/darklib.dart';
import '../../../core/diagnostics/media_diagnostics.dart';
import '../../../core/isolates/heavy_work.dart';
import '../../../core/isolates/task_runner.dart';
import '../../../core/storage/app_temp_cleanup.dart';
import '../../../data/index/index_providers.dart';
import '../../../data/index/media_size_channel.dart';
import '../../../shared/clock.dart';
import '../../../shared/file_size.dart';
import '../../../shared/widgets/widgets.dart';
import '../../../src/rust/api/upscale.dart';
import '../../library/presentation/providers/asset_entity_cache.dart';
import '../../library/presentation/widgets/id_thumbnail.dart';
import '../../settings/providers/advanced_preferences.dart';
import '../../settings/providers/preferences_providers.dart';
import '../../trash/data/trash_repository.dart';
import '../data/compress_estimate_controller.dart';
import '../data/image_compress_task.dart';
import '../data/image_crop_task.dart';
import '../data/image_encoder.dart';
import '../data/image_probe.dart';
import '../data/image_upscale_task.dart';
import '../data/image_upscaler.dart';
import '../data/large_upscale.dart';
import '../data/native_image_encoder.dart';
import '../data/native_image_info.dart';
import '../data/native_in_place_editor.dart';
import '../data/original_rendition.dart';
import '../data/platform_pixels.dart';
import '../data/region_image.dart';
import '../data/source_facts.dart';
import '../domain/compress_edit_spec.dart';
import '../domain/compress_estimator.dart'
    show SourceFamily, SourceFamilyFromMime;
import '../domain/image_format_policy.dart';
import '../../library/presentation/full_res_image.dart';
import 'preview_encodes.dart';
import 'widgets/compress_estimate_card.dart';
import 'widgets/region_tiles.dart';
import '../data/current_asset_bytes.dart';

// ─────────────────────────────────────────────────────────────────────────────
// CompressScreen — comparison preview on top, Auto/Advanced toggle + size
// comparison card right below it, then scrollable settings and save action.
// Also hosts post-edit export for Crop and Upscale so every flow shares the
// same visual comparison, format/quality controls, and copy/replace choices.
// ─────────────────────────────────────────────────────────────────────────────

enum _Mode { auto, advanced }

class CompressScreen extends ConsumerStatefulWidget {
  const CompressScreen({required this.assetIds, this.edit, super.key});
  final List<String> assetIds;
  final CompressEdit? edit;

  @override
  ConsumerState<CompressScreen> createState() => _CompressScreenState();
}

class _CompressScreenState extends ConsumerState<CompressScreen> {
  _Mode _mode = _Mode.auto;
  bool get _advanced => _mode == _Mode.advanced;

  // "Auto" is the user's defaults alone: what was picked under "Advanced"
  // counts, and comes back, only there (user decision 2026-12-25, AUD-49).
  DefaultFormat _autoFormat = DefaultFormat.auto;
  double _autoQuality = 80;
  DefaultFormat _pickedFormat = DefaultFormat.auto;
  double _pickedQuality = 80;
  bool _pickedKeepMetadata = true;
  DefaultFormat get _format => _advanced ? _pickedFormat : _autoFormat;
  double get _quality => _advanced ? _pickedQuality : _autoQuality;
  bool get _keepMetadata => !_advanced || _pickedKeepMetadata;
  // Off by default: the copy gets the current time so it lands at the top of
  // the timeline. The user opts in to keep the original capture date.
  bool _pickedKeepOriginalTime = false;
  bool get _keepOriginalTime => _advanced && _pickedKeepOriginalTime;

  /// The output replaces the original instead of creating a new copy.
  /// Defaults to true for Crop (Edit original) and false for Compress/Upscale.
  bool _replaceOriginal = false;

  /// The result would drop the original's motion, so it is saved as a copy: a
  /// Live Photo's upscale, or the crop of an animation or a Motion Photo.
  bool _copyOnly = false;

  CropCompressEdit? get _crop =>
      widget.edit is CropCompressEdit ? widget.edit as CropCompressEdit : null;
  bool get _isUpscale => widget.edit is UpscaleCompressEdit;

  // Work from ids only — `select all` can hand us thousands. The active
  // preview + estimate are resolved lazily by id; we never build an
  // AssetEntity list.
  List<String> get _ids => widget.assetIds;
  bool get _isSingle => _ids.length == 1;
  Uint8List? _previewBytes;
  int _activeAssetIndex = 0;

  /// Summed original byte size of the WHOLE selection, from the index.
  int _originalBytes = 0;

  // ── Multi-image live size estimate ─────────────────────────────────────
  EstimateResult? _estimate;
  Timer? _estimateDebounce;
  late final _estimator = CompressEstimateController(
    ref,
    // One that is due will ask with the settings the slider stops at.
    onLooked: () {
      if (!(_estimateDebounce?.isActive ?? false)) unawaited(_runEstimate());
    },
  );

  // ── Single-image real encode ──────────────────────────────────────────
  Uint8List? _originBytes;
  Uint8List? _animationBytes;

  // ── A batch with moving images (AUD-57) ───────────────────────────────
  Size? _animationSize; // of [_animationBytes]
  /// The ids known to move: the formats offered keep their motion.
  final _moving = <String>{};

  /// The active moving image's real encode: its size, and the settings it
  /// was made with.
  (DefaultFormat, int, double, int)? _movingEncode;

  /// Queued when the screen goes: until then the comparison's frames would
  /// count in the task's memory check (ANIM-10).
  VoidCallback? _queueOnDispose;

  /// The batch's format: one picked before a moving image was found, or the
  /// user's default, may not keep its motion.
  DefaultFormat get _batchFormat =>
      _moving.isEmpty || ImageFormatPolicy.keepsMotion(_format)
      ? _format
      : DefaultFormat.auto;
  DefaultFormat get _movingFormat =>
      ImageFormatPolicy.movingTarget(_batchFormat);
  String? _originId; // the image [_originBytes] belongs to
  DateTime? _originModified; // its date before it was read
  Uint8List? _originShown; // what the "before" pane draws (IMG-13 on Android)
  int _beforeSize = 0;
  // The active photo's size as the library lists it (IMG-51), the base the
  // result is compared with; null when the index has none.
  int? _listedBytes;
  SourceFacts? _facts; // alpha + HDR of the active source
  bool? get _hasAlpha => _facts?.alpha;
  NativeImageInfo? _info; // real bit depth / alpha / HDR of the source
  // The share of the photo's sides to write (IMG-78); 1 on every opening.
  double _pickedScale = 1;
  double get _scale => _advanced ? _pickedScale : 1;
  bool get _outputGiant => _facts?.scaled(_scale).giant ?? false;

  bool get _sourceIsAvif =>
      _originBytes != null &&
      ImageProbe.sniff(_originBytes!) == SniffedFormat.avif;

  /// Whether Auto is HEIC for the active image (ImageFormatPolicy.resolve).
  bool _preferHeic(FormatCapabilities caps) =>
      _crop != null ||
      (_facts?.autoPrefersHeic(
            caps: caps,
            sourceIsAvif: _sourceIsAvif,
            keepMetadata: _keepMetadata,
            bitDepth: _isSingle ? _bitDepth : 0,
          ) ??
          false);
  // target: 0 = match source (preserves HDR), 8 = SDR
  int _pickedBitDepth = 0;
  int get _bitDepth => _advanced ? _pickedBitDepth : 0;
  EncodedImage? _encoded;
  double _encodeMs = 0; // active image's real encode time (anchors the ETA)
  bool _encoding = false;

  /// Until the active image is encoded as the settings are now, [_encoded] is
  /// of those before (IMG-92).
  bool get _encodeDue => _encoding || (_debounce?.isActive ?? false);
  bool _encodeFailed = false; // the last preview encode failed (no result)
  bool _assetMissing = false; // AssetEntity lookup returned null
  Timer? _debounce;

  // ── Upscale pre-pass state ────────────────────────────────────────────
  bool _upscaling = false;
  Uint8List? _upscaledBytes;

  /// In place of [_upscaledBytes] for a photo above the limit (IMG-75). Ours
  /// to delete until the task takes it.
  LargeUpscale? _upscaledFile;
  bool get _upscaled => _upscaledBytes != null || _upscaledFile != null;
  bool _upscalePlatformDecode = false;
  ImageUpscaleFailure? _upscaleFailure;
  bool _upscaleInsufficientMemory = false;
  HeavyWorkTicket? _upscaleTicket;
  ImageUpscaler? _upscaler;
  // Share of tiles done while upscaling, for the bar on the comparison.
  double? _upscaleProgress;

  /// The time left, for a photo above the limit.
  Duration? _upscaleLeft;

  // Each encode keeps the request it started with; a change makes it stale
  // at once, and the save reuses a result only under its own request (RV-01).
  // It waits in the heavy-work gate like a task (RUN-02).
  final _previews = PreviewEncodes();
  int _loadGen = 0; // the newest _loadActive; an older one publishes nothing
  int _estimateGen = 0; // likewise for _runEstimate

  // The compare panes show both images bounded from afar and read them by
  // tiles when zoomed (PERF-03), so neither is ever decoded whole. A region
  // is null where none reads it (non-AVIF on iOS, M-07; a PQ/HLG AVIF):
  // that pane is then decoded within [_comparePreviewEdge].
  final _compareCtrl = TransformationController();
  final _compareKey = GlobalKey();
  RegionImage? _beforeRegion;
  RegionImage? _afterRegion;
  Uint8List? _encodedShown; // what the "after" pane draws (IMG-13/21)
  static const int _compareBaseEdge = 2048;
  static const int _comparePreviewEdge = 4096;

  @override
  void initState() {
    super.initState();
    _pickedFormat = _autoFormat = ref.read(defaultFormatProvider);
    _pickedQuality = _autoQuality = qualityIntFor(
      ref.read(defaultQualityProvider),
    ).toDouble();
    _replaceOriginal = _crop != null;
    _mode = _Mode.auto;
    _loadActive();
    if (!_isSingle) {
      _loadOriginalBytes();
      unawaited(_findMoving());
    }
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _previews.invalidate();
    _estimateDebounce?.cancel();
    if (!_isSingle) _estimator.close();
    _upscaleTicket?.withdraw();
    _upscaler?.cancel();
    unawaited(_upscaledFile?.delete());
    _compareCtrl.dispose();
    _beforeRegion?.close();
    _afterRegion?.close();
    // After this frame: no provider may change while the tree is torn down.
    if (_queueOnDispose case final queue?) scheduleMicrotask(queue);
    super.dispose();
  }

  Future<void> _loadOriginalBytes() async {
    // Real sizes from the index span the whole selection (no asset.file).
    final facts = await ref.read(mediaIndexDatabaseProvider).factsFor(_ids);
    final sum = facts.fold<int>(0, (s, f) => s + f.sizeBytes);
    if (mounted) setState(() => _originalBytes = sum);
    _scheduleEstimate();
  }

  /// Which of the selection move, for the formats to offer: GIFs by name, and
  /// WebP and AVIF by the first bytes of their files.
  Future<void> _findMoving() async {
    final facts = await ref
        .read(mediaIndexDatabaseProvider)
        .estimateFactsFor(_ids);
    final unsure = <String>[];
    final moving = <String>{};
    for (final f in facts) {
      final family = SourceFamilyFromMime.ofRow(f.mimeType, f.title);
      if (family == SourceFamily.gif) moving.add(f.id);
      if (family == SourceFamily.webp || family == SourceFamily.avif) {
        unsure.add(f.id);
      }
    }
    _addMoving(moving);
    for (var i = 0; i < unsure.length && mounted; i += 100) {
      final heads = await MediaSizeChannel.getHeads(
        unsure.sublist(i, math.min(i + 100, unsure.length)),
      );
      _addMoving({
        for (final MapEntry(:key, :value) in heads.entries)
          if (isAnimationContainer(value)) key,
      });
    }
  }

  void _addMoving(Set<String> ids) {
    if (!mounted || _moving.containsAll(ids)) return;
    final before = _request(_originId);
    setState(() => _moving.addAll(ids));
    if (_request(_originId) != before) _scheduleEncode();
    _scheduleEstimate();
  }

  /// An edited iOS photo reads its smaller rendition, but the library lists
  /// the original's size: the result is compared with what the user saw
  /// (IMG-51). Runs beside the load; until it answers, or when the index has
  /// no size, the bytes read stand in.
  Future<void> _loadListedBytes(String id, int gen) async {
    List<({int sizeBytes, int width, int height})> facts;
    try {
      facts = await ref.read(mediaIndexDatabaseProvider).factsFor([id]);
    } catch (_) {
      MediaDiagnostics.record(
        MediaBackend.gallery,
        MediaOperation.read,
        MediaDiagnosticCode.exception,
      );
      return;
    }
    if (!mounted || gen != _loadGen || facts.isEmpty) return;
    final listed = facts.first.sizeBytes;
    setState(() {
      _listedBytes = listed;
      if (_originId == id) _beforeSize = listed;
    });
  }

  /// Load the ACTIVE image (single, or the one selected in the batch switcher):
  /// origin + thumbnail + alpha/HDR probe, then run any pre-pass (Crop/Upscale)
  /// and kick a real encode for the preview.
  Future<void> _loadActive() async {
    if (_ids.isEmpty) return;
    final gen = ++_loadGen;
    final id = _ids[_activeAssetIndex];
    AssetEntity? entity;
    try {
      entity = await AssetEntityCache.load(id);
    } catch (_) {
      entity = null;
    }
    if (!mounted || gen != _loadGen) return;
    _listedBytes = null;
    _originModified = entity?.modifiedDateTime;
    unawaited(_loadListedBytes(id, gen));
    if (entity == null) {
      setState(() {
        _assetMissing = true;
        _encodeFailed = true;
        if (_isUpscale) _upscaleFailure = ImageUpscaleFailure.read;
      });
      return;
    }
    // Only the dimmed backdrop while encoding: the library may give none
    // (UI-10: iOS Photos makes none for a 10-bit AVIF), which must not stop
    // the panes, which come from the original.
    Uint8List? thumb;
    try {
      thumb = await entity.thumbnailDataWithSize(
        const ThumbnailSize.square(1080),
      );
    } catch (_) {
      thumb = null;
    }
    if (thumb == null) {
      MediaDiagnostics.record(
        MediaBackend.gallery,
        MediaOperation.display,
        MediaDiagnosticCode.unavailable,
      );
    } else if (widget.edit == null && mounted && gen == _loadGen) {
      // On screen while the original is read and inspected (AUD-49). An edit's
      // picture is not this one.
      setState(() => _previewBytes = thumb);
    }
    Uint8List? origin;
    try {
      origin = await CurrentAssetBytes.read(entity);
    } catch (_) {
      origin = null;
    }
    if (!mounted || gen != _loadGen) return;

    final animated = origin != null && await isAnimatedImage(origin);
    if (!mounted || gen != _loadGen) return;
    if (_crop == null && !_isUpscale && animated) {
      Size? size;
      try {
        if (!_isSingle) size = await animationDimensions(origin);
      } catch (_) {
        MediaDiagnostics.record(
          MediaBackend.imageEncoder,
          MediaOperation.display,
          MediaDiagnosticCode.exception,
        );
      }
      if (!mounted || gen != _loadGen) return;
      setState(() {
        _animationBytes = origin;
        _animationSize = size;
        _encodeFailed = !_isSingle && size == null;
      });
      if (!_isSingle) _addMoving({id});
      return;
    }

    if (_crop case final crop?) {
      await _loadCroppedActive(
        gen: gen,
        id: id,
        thumb: thumb,
        origin: origin,
        crop: crop,
      );
      return;
    }

    if (_isUpscale) {
      await _loadUpscaleActive(
        gen: gen,
        id: id,
        entity: entity,
        thumb: thumb,
        origin: origin,
        animated: animated,
      );
      return;
    }

    final facts = origin == null ? null : await SourceInspector.inspect(origin);
    final info = origin == null ? null : await NativeImageProbe.probe(origin);
    final region = origin == null ? null : await RegionImage.open(origin);
    final shown = origin == null
        ? null
        : await PlatformPixels.forDisplay(
            origin,
            maxEdge: region != null ? _compareBaseEdge : _comparePreviewEdge,
          );
    if (!mounted || gen != _loadGen) {
      await region?.close();
      return;
    }
    setState(() {
      _previewBytes = thumb;
      _originBytes = origin;
      _originId = id;
      _originShown = shown;
      _beforeRegion?.close();
      _beforeRegion = region;
      _beforeSize = _listedBytes ?? origin?.length ?? 0;
      _facts = facts;
      _info = info;
      _encodeFailed = origin == null;
    });
    _scheduleEncode(wait: Duration.zero);
  }

  Future<void> _loadCroppedActive({
    required int gen,
    required String id,
    required Uint8List? thumb,
    required Uint8List? origin,
    required CropCompressEdit crop,
  }) async {
    final caps = ref.read(formatCapabilitiesProvider);
    final facts = origin == null ? null : await SourceInspector.inspect(origin);
    final info = origin == null ? null : await NativeImageProbe.probe(origin);
    final copyOnly =
        origin != null &&
        NativeImageEncoder.android &&
        await ImageCropTask.losesMotion(origin);
    final cropGiant = ImageFormatPolicy.isGiant(
      width: crop.outWidth,
      height: crop.outHeight,
    );

    Uint8List? beforeCroppedPng;
    if (origin != null) {
      try {
        if (!cropGiant) {
          beforeCroppedPng = (await ImageCropTask.crop(
            origin,
            rotationQuarters: crop.rotationQuarters,
            flipH: crop.flipH,
            flipV: crop.flipV,
            cropFraction: crop.cropFraction,
            format: DefaultFormat.png,
            quality: 100,
            keepMetadata: false,
            caps: caps,
          ))?.bytes;
        } else {
          final previewPng = await OriginalRendition.png(
            origin,
            maxEdge: _compareBaseEdge,
          );
          if (previewPng != null) {
            beforeCroppedPng = (await ImageCropTask.crop(
              previewPng,
              rotationQuarters: crop.rotationQuarters,
              flipH: crop.flipH,
              flipV: crop.flipV,
              cropFraction: crop.cropFraction,
              format: DefaultFormat.png,
              quality: 100,
              keepMetadata: false,
              caps: caps,
            ))?.bytes;
          }
        }
      } catch (_) {
        beforeCroppedPng = null;
      }
    }

    final region = beforeCroppedPng == null || cropGiant
        ? null
        : await RegionImage.open(beforeCroppedPng);
    final shown = beforeCroppedPng == null
        ? null
        : await PlatformPixels.forDisplay(
            beforeCroppedPng,
            maxEdge: region != null ? _compareBaseEdge : _comparePreviewEdge,
          );
    if (!mounted || gen != _loadGen) {
      await region?.close();
      return;
    }
    setState(() {
      _copyOnly = copyOnly;
      if (copyOnly) _replaceOriginal = false;
      _previewBytes = beforeCroppedPng ?? thumb;
      _originBytes = origin;
      _originId = id;
      _originShown = shown;
      _beforeRegion?.close();
      _beforeRegion = region;
      _beforeSize = _listedBytes ?? origin?.length ?? 0;
      _facts = facts;
      _info = info;
      _encodeFailed = origin == null;
    });
    _scheduleEncode(wait: Duration.zero);
  }

  Future<void> _loadUpscaleActive({
    required int gen,
    required String id,
    required AssetEntity entity,
    required Uint8List? thumb,
    required Uint8List? origin,
    required bool animated,
  }) async {
    final region = origin == null ? null : await RegionImage.open(origin);
    final shown = origin == null
        ? null
        : await PlatformPixels.forDisplay(
            origin,
            maxEdge: region != null ? _compareBaseEdge : _comparePreviewEdge,
          );
    if (!mounted || gen != _loadGen) {
      await region?.close();
      return;
    }
    setState(() {
      _previewBytes = thumb ?? shown;
      _originBytes = origin;
      _originId = id;
      _originShown = shown;
      _beforeRegion?.close();
      _beforeRegion = region;
      _beforeSize = _listedBytes ?? origin?.length ?? 0;
      _upscaledBytes = null;
      unawaited(_upscaledFile?.delete());
      _upscaledFile = null;
      _copyOnly = entity.isLivePhoto;
      if (_copyOnly) _replaceOriginal = false;
      _upscalePlatformDecode = false;
      _upscaleFailure = origin == null ? ImageUpscaleFailure.read : null;
      _upscaleInsufficientMemory = false;
      _upscaling = origin != null;
      _upscaleProgress = null;
      _upscaleLeft = null;
      _encodeFailed = origin == null;
    });
    if (origin == null) return;

    if (entity.type != AssetType.image || animated) {
      if (!mounted || gen != _loadGen) return;
      setState(() {
        _upscaling = false;
        _encodeFailed = true;
        _upscaleFailure = ImageUpscaleFailure.animated;
      });
      return;
    }

    if (!await DarkLibCore.ensureReady()) {
      if (!mounted || gen != _loadGen) return;
      setState(() {
        _upscaling = false;
        _encodeFailed = true;
        _upscaleFailure = ImageUpscaleFailure.engine;
      });
      return;
    }

    final ImageUpscalePlan plan;
    try {
      plan = await planImageUpscale(
        source: origin,
        allowLarge: ref.read(advancedSettingsProvider).largeUpscale,
      );
    } on String catch (code) {
      if (!mounted || gen != _loadGen) return;
      setState(() {
        _upscaling = false;
        _encodeFailed = true;
        _upscaleFailure = ImageUpscaleFailure.fromNative(code);
      });
      return;
    }
    if (!mounted || gen != _loadGen) return;

    final ticket = _upscaleTicket = HeavyWorkTicket();
    Uint8List? upscaledPng;
    final output = plan.large ? await LargeUpscale.newFile() : null;
    final pace = output == null ? null : TilePace();
    LargeUpscale? large;
    try {
      upscaledPng = await HeavyWork.instance.run(
        ticket: ticket,
        estimateBytes: plan.workingBytes + origin.lengthInBytes * 2,
        body: () async {
          if (!mounted || gen != _loadGen) return null;
          final Uint8List? normalized;
          if (plan.platformDecode) {
            // An SDR rendition, as in ImageUpscaleTask.
            normalized = await NativeImageEncoder.bakeUpright(
              source: origin,
              keepMetadata: false,
              keepOriginalTime: false,
              toSdr: true,
              colours: BakeColours.srgb,
            );
            if (normalized == null) throw ImageUpscaleFailure.read;
          } else {
            normalized = null;
          }
          if (!mounted || gen != _loadGen) return null;
          _upscaler?.cancel();
          final upscaler = _upscaler = ImageUpscaler();
          try {
            return await upscaler.run(
              source: origin,
              normalized: normalized,
              output: output,
              onProgress: (done, total) {
                final left = pace?.left(done, total);
                if (!mounted || gen != _loadGen) return;
                setState(() {
                  _upscaleProgress = done / total;
                  _upscaleLeft = left;
                });
              },
            );
          } finally {
            if (identical(_upscaler, upscaler)) _upscaler = null;
          }
        },
      );
      if (output != null && upscaledPng != null) {
        large = await LargeUpscale.read(output);
      }
    } on InsufficientMemory {
      if (!mounted || gen != _loadGen) return;
      setState(() {
        _upscaling = false;
        _encodeFailed = true;
        _upscaleInsufficientMemory = true;
      });
      return;
    } on HeavyWorkWithdrawn {
      return;
    } on ImageUpscaleFailure catch (failure) {
      if (!mounted || gen != _loadGen) return;
      setState(() {
        _upscaling = false;
        _encodeFailed = true;
        _upscaleFailure = failure;
      });
      return;
    } catch (_) {
      if (!mounted || gen != _loadGen) return;
      setState(() {
        _upscaling = false;
        _encodeFailed = true;
        _upscaleFailure = ImageUpscaleFailure.engine;
      });
      return;
    } finally {
      if (identical(_upscaleTicket, ticket)) {
        _upscaleTicket = null;
      }
      // Failed, cancelled or left: nobody takes the file.
      if (output != null && (large == null || !mounted || gen != _loadGen)) {
        unawaited(AppTempCleanup.deleteFileIfExists(output.path));
      }
    }

    if (!mounted || gen != _loadGen || upscaledPng == null) return;
    final upscaledFacts =
        large?.facts ?? await SourceInspector.inspect(upscaledPng);
    final upscaledInfo = large == null
        ? await NativeImageProbe.probe(upscaledPng)
        : null;
    if (!mounted || gen != _loadGen) return;
    setState(() {
      _upscaledBytes = large == null ? upscaledPng : null;
      _upscaledFile = large;
      _upscalePlatformDecode = plan.platformDecode;
      _facts = upscaledFacts;
      _info = upscaledInfo;
      _upscaling = false;
      _encodeFailed = false;
    });
    unawaited(_runEncode());
  }

  /// Debounced real encode of the ACTIVE image — re-runs when format / quality /
  /// metadata change, without thrashing on every slider tick. Runs for both
  /// single and multi (multi uses it as the preview and in the estimate).
  /// A photo just loaded has no slider to [wait] for (AUD-49).
  void _scheduleEncode({Duration wait = const Duration(milliseconds: 350)}) {
    if (_originBytes == null) return;
    if (_isUpscale && !_upscaled) return;
    // What is in flight was asked for other settings.
    _previews.invalidate();
    _debounce?.cancel();
    _debounce = Timer(wait, _runEncode);
  }

  Future<void> _runEncode() async {
    final src = _originBytes;
    final upscaled = _upscaledBytes;
    final request = _request(_originId);
    if (src == null || request == null) return;
    if (_isUpscale && !_upscaled) return;
    // One encode of this screen at a time; a change meanwhile runs next (C2).
    if (!_previews.start()) return;
    try {
      final caps = ref.read(formatCapabilitiesProvider);
      final crop = _crop;
      final giant = crop != null
          ? ImageFormatPolicy.isGiant(
              width: crop.outWidth,
              height: crop.outHeight,
            )
          : _outputGiant;
      final target = ImageFormatPolicy.resolve(
        choice: request.format,
        hasAlpha: _hasAlpha,
        caps: caps,
        giant: giant,
        preferHeic: _preferHeic(caps),
      );
      final job = _previews.begin(request);
      setState(() {
        _encoding = true;
        _encodeFailed = false;
      });
      // Show the estimate without it and a spinner while encoding.
      if (!_isSingle) _scheduleEstimate();
      try {
        final sw = Stopwatch()..start();
        final EncodedImage result;
        if (crop != null) {
          final cropped = await ImageCropTask.crop(
            src,
            rotationQuarters: crop.rotationQuarters,
            flipH: crop.flipH,
            flipV: crop.flipV,
            cropFraction: crop.cropFraction,
            format: request.format,
            quality: request.quality,
            keepMetadata: request.keepMetadata,
            keepOriginalTime: request.keepOriginalTime,
            bitDepth: request.bitDepth,
            caps: caps,
            ticket: job.ticket,
            allowFormatFallback:
                !_replaceOriginal && request.format == DefaultFormat.auto,
          );
          if (cropped == null) {
            throw StateError('Crop preview cancelled');
          }
          result = cropped;
        } else if (_upscaledFile case final large?) {
          result = await ImageUpscaleTask.encodeLarge(
            upscaled: large,
            originalSource: src,
            platformDecode: _upscalePlatformDecode,
            format: request.format,
            quality: request.quality,
            keepMetadata: request.keepMetadata,
            keepOriginalTime: request.keepOriginalTime,
            bitDepth: request.bitDepth,
            caps: caps,
            ticket: job.ticket,
          );
        } else if (_isUpscale) {
          result = await ImageUpscaleTask.encodeUpscaled(
            upscaledPng: upscaled!,
            originalSource: src,
            platformDecode: _upscalePlatformDecode,
            format: request.format,
            quality: request.quality,
            keepMetadata: request.keepMetadata,
            keepOriginalTime: request.keepOriginalTime,
            bitDepth: request.bitDepth,
            caps: caps,
            upscaledFacts: _facts,
            ticket: job.ticket,
            allowFormatFallback: request.format == DefaultFormat.auto,
          );
        } else {
          result = await ImageEncoder.encode(
            source: src,
            target: target.format,
            allowFormatFallback: request.format == DefaultFormat.auto,
            quality: request.quality,
            facts:
                _facts ??
                const SourceFacts(alpha: null, directHdr: null, gainMap: null),
            keepMetadata: request.keepMetadata,
            keepOriginalTime: request.keepOriginalTime,
            bitDepth: request.bitDepth,
            scale: request.scale,
            ticket: job.ticket,
          );
        }
        sw.stop();
        if (!mounted || !_previews.isCurrent(job)) return;
        final region = await RegionImage.open(result.bytes);
        final shown = await PlatformPixels.forDisplay(
          result.bytes,
          maxEdge: region != null ? _compareBaseEdge : _comparePreviewEdge,
        );
        if (!mounted || !_previews.complete(job, result)) {
          await region?.close();
          return;
        }
        setState(() {
          _encoded = result;
          _encodedShown = shown;
          _afterRegion?.close();
          _afterRegion = region;
          _encodeMs = sw.elapsedMicroseconds / 1000.0;
          _encoding = false;
        });
        if (!_isSingle) {
          _runEstimate(); // with this photo's real size and time
        }
      } catch (_) {
        if (!mounted || !_previews.isCurrent(job)) return;
        // No result for these settings: never show the previous ones' instead.
        _previews.clear();
        setState(() {
          _encoding = false;
          _encodeFailed = true;
          _encoded = null;
          _encodedShown = null;
          _afterRegion?.close();
          _afterRegion = null;
        });
        if (!_isSingle) _runEstimate();
      }
    } finally {
      if (_previews.end() && mounted && !(_debounce?.isActive ?? false)) {
        unawaited(_runEncode());
      }
    }
  }

  /// Debounced batch estimate (multi only), see [CompressEstimateController].
  void _scheduleEstimate() {
    if (_isSingle || _ids.isEmpty) return;
    _estimateDebounce?.cancel();
    _estimateDebounce = Timer(const Duration(milliseconds: 250), _runEstimate);
  }

  Future<void> _runEstimate() async {
    if (_isSingle || !mounted) return;
    final gen = ++_estimateGen;
    final q = _quality.round();
    // The active image's real encode, once it is in.
    final moving = switch (_movingEncode) {
      (final format, final quality, final scale, final bytes)
          when format == _movingFormat && quality == q && scale == _scale =>
        bytes,
      _ => null,
    };
    final anchored = _encoded != null && !_encodeDue || moving != null;
    final res = await _estimator.estimate(
      ids: _ids,
      target: _batchFormat,
      quality: q,
      scale: _scale,
      bitDepth: _bitDepth,
      moving: _moving,
      anchorId: anchored ? _ids[_activeAssetIndex] : null,
      anchorRealBytes: anchored ? moving ?? _encoded!.bytes.length : null,
      anchorMs: anchored && moving == null ? _encodeMs : null,
    );
    // A newer estimate (other settings) runs or ran: this one is stale.
    if (!mounted || gen != _estimateGen || res == null) return;
    setState(
      () => _estimate = EstimateResult(
        size: res.size,
        refining: res.refining || _encodeDue,
        etaSeconds: res.etaSeconds,
      ),
    );
  }

  bool get _hasResult => !_upscaling && !_encoding && _encoded != null;

  /// Shows the full-resolution encode, or a dimmed source until it is ready.
  Widget _afterWidget() {
    final enc = _encoded;
    if (!_hasResult || enc == null) {
      final bytes = _previewBytes;
      if (bytes == null) return const SizedBox.shrink();
      return Opacity(
        opacity: .3,
        child: Image.memory(
          bytes,
          width: double.infinity,
          height: double.infinity,
          fit: BoxFit.contain,
          gaplessPlayback: true,
        ),
      );
    }
    // The comparison is for zooming in on REAL compression artefacts: the
    // tiles in view come at full detail. Android shows a HEIC or AVIF through
    // its bridge (IMG-13, and the HEIC's profile, IMG-21).
    final shown = _encodedShown ?? enc.bytes;
    final region = _afterRegion;
    if (region != null) {
      return _tiledPane(_bounded(shown, _compareBaseEdge), region);
    }
    if (identical(shown, enc.bytes) && enc.format == DefaultFormat.avif) {
      return SizedBox.expand(
        child: AvifImage.memory(enc.bytes, fit: BoxFit.contain),
      );
    }
    return _bounded(shown, _comparePreviewEdge);
  }

  /// [bytes] decoded within [maxEdge]; the thumbnail if they will not decode.
  Widget _bounded(Uint8List bytes, int maxEdge) => Image(
    image: boundedImage(bytes, maxEdge),
    width: double.infinity,
    height: double.infinity,
    fit: BoxFit.contain,
    gaplessPlayback: true,
    errorBuilder: (_, __, ___) => _previewBytes != null
        ? Image.memory(
            _previewBytes!,
            width: double.infinity,
            height: double.infinity,
            fit: BoxFit.contain,
          )
        : const SizedBox.shrink(),
  );

  /// A pane read by tiles: [base] from afar, [region]'s tiles in view once
  /// zoomed past it, in one box of the image's shape.
  Widget _tiledPane(Widget base, RegionImage region) => AspectRatio(
    aspectRatio: region.width / region.height,
    child: Stack(
      fit: StackFit.expand,
      children: [
        base,
        RegionTiles(
          region: region,
          transform: _compareCtrl,
          baseLongEdge: _compareBaseEdge,
          viewportKey: _compareKey,
        ),
      ],
    ),
  );

  /// The "before" pane: the original (or cropped lossless source), its tiles in
  /// view at full detail when zoomed, with the quick thumbnail as placeholder.
  Widget _beforeWidget() {
    final origin = _originShown;
    final region = _beforeRegion;
    if (origin != null && region != null) {
      return _tiledPane(_bounded(origin, _compareBaseEdge), region);
    }
    if (origin != null) return _bounded(origin, _comparePreviewEdge);
    final thumb = _previewBytes;
    if (thumb == null) return const SizedBox.shrink();
    return Image.memory(
      thumb,
      width: double.infinity,
      height: double.infinity,
      fit: BoxFit.contain,
      gaplessPlayback: true,
    );
  }

  /// Light note on a format: only what the active image has and that choice
  /// drops (user decision 2026-09-29). Never a warning; nothing for images
  /// without transparency or HDR.
  String? _formatNote(DefaultFormat choice) {
    final facts = _facts;
    if (facts == null) return null;
    final crop = _crop;
    final giant = crop != null
        ? ImageFormatPolicy.isGiant(
            width: crop.outWidth,
            height: crop.outHeight,
          )
        : _outputGiant;
    final caps = ref.read(formatCapabilitiesProvider);
    final resolved = ImageFormatPolicy.resolve(
      choice: choice,
      hasAlpha: facts.alpha,
      caps: caps,
      giant: giant,
      preferHeic: _preferHeic(caps),
    ).format;
    final lost = ImageFormatPolicy.losses(
      format: resolved,
      sourceAlpha: facts.alpha == true,
      sourceDirectHdr: facts.directHdr == true,
      sourceGainMap: facts.gainMap == true,
      // An AVIF's gain map stays only at its own size (IMG-78).
      sourceIsAvif: _scale >= 1 && _sourceIsAvif,
      keepMetadata: _keepMetadata,
      platformCopiesGainMap: Platform.isIOS,
    );
    final l = AppLocalizations.of(context);
    return switch (lost) {
      (alpha: true, hdr: true) => l.formatNoteNoAlphaNoHdr,
      (alpha: true, hdr: false) => l.formatNoteNoAlpha,
      (alpha: false, hdr: true) => l.formatNoteNoHdr,
      (alpha: false, hdr: false) => null,
    };
  }

  String? _upscaleErrorMessage(AppLocalizations l) {
    if (_upscaleInsufficientMemory) return l.photoMemoryFailed;
    return switch (_upscaleFailure) {
      ImageUpscaleFailure.read => l.upscaleReadFailed,
      ImageUpscaleFailure.unsupported => l.upscaleUnsupported,
      ImageUpscaleFailure.animated => l.upscaleAnimated,
      ImageUpscaleFailure.tooLarge => l.upscaleTooLarge,
      ImageUpscaleFailure.encode => l.upscaleEncodeFailed,
      ImageUpscaleFailure.save => l.upscaleSaveFailed,
      ImageUpscaleFailure.engine => l.upscaleEngineFailed,
      null => null,
    };
  }

  void _switchActive(int newIndex) {
    if (newIndex == _activeAssetIndex) return;
    // The previous image's encode, pending or done, is not this one's; nor
    // are its bytes and facts, which a settings change would encode.
    _debounce?.cancel();
    _previews.invalidate();
    _previews.clear();
    setState(() {
      _activeAssetIndex = newIndex;
      _previewBytes = null;
      _originBytes = null;
      _animationBytes = null;
      _animationSize = null;
      _movingEncode = null;
      _originId = null;
      _originShown = null;
      _facts = null;
      _info = null;
      _encoding = false;
      _encodeFailed = false;
      _assetMissing = false;
      _encoded = null;
      _encodedShown = null;
      _beforeRegion?.close();
      _beforeRegion = null;
      _afterRegion?.close();
      _afterRegion = null;
      _compareCtrl.value = Matrix4.identity();
    });
    HapticFeedback.selectionClick();
    _loadActive();
  }

  bool _offersFormat(
    DefaultFormat f, {
    required bool giant,
    required FormatCapabilities caps,
  }) =>
      ImageFormatPolicy.offers(
        f,
        giant: giant,
        hasAlpha: _hasAlpha,
        caps: caps,
      ) &&
      (_moving.isEmpty || ImageFormatPolicy.keepsMotion(f)) &&
      (_crop == null ||
          !_replaceOriginal ||
          NativeInPlaceEditor.supportsFormat(f));

  /// The current settings for image [id]; null without one. The depth is
  /// the user's within what the resolved format offers (IMG-23).
  PreviewRequest? _request(String? id) {
    if (id == null) return null;
    final caps = ref.read(formatCapabilitiesProvider);
    final crop = _crop;
    final giant = crop != null
        ? ImageFormatPolicy.isGiant(
            width: crop.outWidth,
            height: crop.outHeight,
          )
        : _outputGiant;
    final chosen = _offersFormat(_format, giant: giant, caps: caps)
        ? _format
        : DefaultFormat.auto;
    final resolved = ImageFormatPolicy.resolve(
      choice: chosen,
      hasAlpha: _hasAlpha,
      caps: caps,
      giant: giant,
      preferHeic: _preferHeic(caps),
    ).format;
    return PreviewRequest(
      assetId: id,
      format: chosen,
      quality: _quality.round(),
      keepMetadata: _keepMetadata,
      // A replaced original keeps its capture time.
      keepOriginalTime: _replaceOriginal || _keepOriginalTime,
      bitDepth: _isSingle
          ? ImageFormatPolicy.depthFor(_bitDepth, resolved, caps)
          : 0,
      scale: _scale,
      replaceOriginal: _replaceOriginal,
    );
  }

  void _apply() {
    if (_ids.isEmpty) return;
    if (_isUpscale && (_upscaling || !_upscaled)) return;
    HapticFeedback.lightImpact();
    final l = AppLocalizations.of(context);
    final q = _quality.round();
    final activeId = _ids[_activeAssetIndex];
    final request = _request(activeId)!;
    final caps = ref.read(formatCapabilitiesProvider);
    // Hand the task the active image's already-finished encode when it was made
    // for this image and exactly these settings (RV-01).
    final reuse = _previews.reusable(request);

    if (_crop case final crop?) {
      unawaited(
        ref
            .read(taskRunnerProvider.notifier)
            .enqueue(
              ImageCropTask(
                assetId: activeId,
                rotationQuarters: crop.rotationQuarters,
                flipH: crop.flipH,
                flipV: crop.flipV,
                cropFraction: crop.cropFraction,
                format: request.format,
                quality: q,
                keepMetadata: _keepMetadata,
                keepOriginalTime: _replaceOriginal ? true : _keepOriginalTime,
                bitDepth: request.bitDepth,
                precomputed: reuse,
                previewModified: _originModified,
                replaceOriginal: _replaceOriginal,
                trash: ref.read(trashRepositoryProvider),
                caps: caps,
              ),
            ),
      );
      HaynSnack.success(context, l.cropApplied);
      Navigator.of(context).pop(true);
      return;
    }

    if (_isUpscale) {
      // The task's from here on.
      final large = _upscaledFile;
      _upscaledFile = null;
      unawaited(
        ref
            .read(taskRunnerProvider.notifier)
            .enqueue(
              ImageUpscaleTask(
                sourceAssetId: activeId,
                format: request.format,
                quality: q,
                keepMetadata: _keepMetadata,
                keepOriginalTime: _keepOriginalTime,
                bitDepth: request.bitDepth,
                replaceOriginal: _replaceOriginal,
                precomputed: reuse,
                previewModified: _originModified,
                upscaledBytes: _upscaledBytes,
                upscaledFile: large,
                allowLarge: large != null,
                platformDecode: _upscalePlatformDecode,
                trash: ref.read(trashRepositoryProvider),
                caps: caps,
              ),
            ),
      );
      HaynSnack.success(context, l.upscaleQueued);
      Navigator.of(context).pop(true);
      return;
    }

    final runner = ref.read(taskRunnerProvider.notifier);
    final task = ImageCompressTask(
      assetIds: _ids,
      format: _batchFormat,
      quality: q,
      keepMetadata: _keepMetadata,
      keepOriginalTime: _keepOriginalTime,
      bitDepth: request.bitDepth,
      scale: request.scale,
      smallAvif: ref.read(advancedSettingsProvider).smallAvif,
      precomputedId: reuse == null ? null : activeId,
      precomputed: reuse,
      previewModified: _originModified,
      replaceOriginal: _replaceOriginal,
      trash: ref.read(trashRepositoryProvider),
    );
    void queue() => unawaited(runner.enqueue(task));
    if (_animationBytes == null) {
      queue();
    } else {
      _queueOnDispose = queue;
    }
    HaynSnack.success(context, l.compressQueued(1));
    Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final hc = context.hc;
    final theme = Theme.of(context);
    if (_animationBytes case final bytes?
        when _isSingle && _crop == null && !_isUpscale) {
      return CompressAnimationScreen(assetId: _ids.single, bytes: bytes);
    }
    final isBatch = _ids.length > 1;
    final crop = _crop;
    final caps = ref.watch(formatCapabilitiesProvider);
    final giant = crop != null
        ? ImageFormatPolicy.isGiant(
            width: crop.outWidth,
            height: crop.outHeight,
          )
        : _outputGiant;
    bool offered(DefaultFormat f) => _offersFormat(f, giant: giant, caps: caps);
    final shownFormat = offered(_format) ? _format : DefaultFormat.auto;
    final animation = _animationBytes;
    final animationSize = _animationSize;
    final autoResolved = animation != null
        ? ImageFormatPolicy.movingTarget(DefaultFormat.auto)
        : ImageFormatPolicy.resolve(
            choice: DefaultFormat.auto,
            hasAlpha: _hasAlpha,
            caps: caps,
            giant: giant,
            preferHeic: _preferHeic(caps),
          ).format;
    final upscaleError = _upscaleErrorMessage(l);
    final sourceError =
        upscaleError ?? (_assetMissing ? l.upscaleReadFailed : null);
    final placeholderError =
        sourceError ?? (_encodeFailed ? l.compressPreviewFailed : null);
    final previewLoading =
        _upscaling ||
        (_encoding || (_encoded == null && !_encodeFailed)) &&
            sourceError == null;
    final canSave =
        (!_isSingle || !_assetMissing) &&
        (!_isUpscale || (!_upscaling && _upscaled));

    final title = crop != null
        ? l.toolCrop
        : _isUpscale
        ? l.toolUpscale
        : l.compressTitle;
    final actionLabel = _copyOnly
        ? l.compressSaveModeCopy
        : (crop != null || _isUpscale)
        ? l.commonSave
        : isBatch
        ? '${l.compressTitle} (${_ids.length})'
        : l.compressTitle;

    return HaynScaffold(
      appBar: HaynModalAppBar(
        title: title,
        onDone: canSave ? _apply : null,
        doneLabel: (crop != null || _isUpscale) ? l.commonSave : l.commonDone,
      ),
      // The preview + Auto/Advanced toggle + size card stay FIXED at the top;
      // only the settings and save options below scroll.
      body: Column(
        children: [
          // ── Fixed: comparison preview ─────────────────────────────────
          Padding(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.md,
              AppSpacing.s2,
              AppSpacing.md,
              0,
            ),
            child: AspectRatio(
              aspectRatio: 4 / 3,
              // The panes come from the original; the library may give no
              // thumbnail (UI-10: iOS Photos makes none for a 10-bit AVIF).
              child: animation != null && animationSize != null
                  ? AnimationComparison(
                      key: ValueKey(_ids[_activeAssetIndex]),
                      assetId: _ids[_activeAssetIndex],
                      bytes: animation,
                      sourceSize: animationSize,
                      format: _movingFormat == DefaultFormat.avif
                          ? PhotoFormat.avif
                          : PhotoFormat.webp,
                      maxEdge: scaledEdge(animationSize, _scale),
                      quality: _quality.round(),
                      onEncoded: (bytes) {
                        _movingEncode = (
                          _movingFormat,
                          _quality.round(),
                          _scale,
                          bytes,
                        );
                        _runEstimate();
                      },
                    )
                  : (_originShown ?? _previewBytes) == null
                  ? Container(
                      decoration: BoxDecoration(
                        color: hc.surfaceSunken,
                        borderRadius: BorderRadius.circular(AppRadius.lg),
                      ),
                      child: Center(
                        child: placeholderError != null
                            ? Padding(
                                padding: const EdgeInsets.all(AppSpacing.md),
                                child: Text(
                                  placeholderError,
                                  textAlign: TextAlign.center,
                                  style: theme.textTheme.bodyMedium?.copyWith(
                                    color: hc.text2,
                                  ),
                                ),
                              )
                            : const CircularProgressIndicator(strokeWidth: 2.4),
                      ),
                    )
                  : HaynComparisonViewer(
                      key: _compareKey,
                      controller: _compareCtrl,
                      beforeLabel: l.compressOriginalLabel,
                      afterLabel: _isUpscale
                          ? l.upscaleAfterLabel
                          : l.compressPreviewLabel,
                      before: _beforeWidget(),
                      after: _afterWidget(),
                      afterReady: _hasResult,
                      statusLabel: _upscaling
                          ? l.upscaleComputing
                          : upscaleError ??
                                (previewLoading
                                    ? l.compressComputing
                                    : _encoded == null
                                    ? l.compressPreviewFailed
                                    : null),
                      statusLoading: previewLoading,
                      statusProgress: _upscaling ? _upscaleProgress : null,
                      statusDetail: switch (_upscaleLeft) {
                        final left? when _upscaling =>
                          '${l.videoReviewRemaining} ${formatClock(left)}',
                        _ => null,
                      },
                    ),
            ),
          ),

          // ── Fixed: asset switcher (only when batch) ───────────────────
          if (isBatch)
            Padding(
              padding: const EdgeInsets.fromLTRB(
                AppSpacing.md,
                AppSpacing.s2,
                AppSpacing.md,
                0,
              ),
              child: SizedBox(
                height: 56,
                child: ListView.separated(
                  scrollDirection: Axis.horizontal,
                  itemCount: _ids.length,
                  separatorBuilder: (_, __) =>
                      const SizedBox(width: AppSpacing.s2),
                  itemBuilder: (ctx, i) => _AssetSwitcherTile(
                    id: _ids[i],
                    selected: i == _activeAssetIndex,
                    onTap: () => _switchActive(i),
                  ),
                ),
              ),
            ),

          // ── Fixed: Auto/Advanced toggle ───────────────────────────────
          Padding(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.md,
              AppSpacing.s3,
              AppSpacing.md,
              AppSpacing.s3,
            ),
            child: HaynSegmentedPill<_Mode>(
              value: _mode,
              onChanged: (m) {
                if (m == _mode) return;
                final before = _request(_originId);
                setState(() => _mode = m);
                if (_request(_originId) != before) _scheduleEncode();
                _scheduleEstimate();
              },
              items: [
                HaynSegmentItem(value: _Mode.auto, label: l.compressModeAuto),
                HaynSegmentItem(
                  value: _Mode.advanced,
                  label: l.compressModeAdvanced,
                ),
              ],
            ),
          ),

          // ── Fixed (single): before → after file size directly under toggle
          if (_isSingle)
            Padding(
              padding: const EdgeInsets.fromLTRB(
                AppSpacing.md,
                0,
                AppSpacing.md,
                AppSpacing.s3,
              ),
              child: CompressResultCard(
                encoding: _upscaling || _encoding,
                failed: _encodeFailed || sourceError != null,
                beforeBytes: _beforeSize,
                encoded: _encoded,
                loadingLabel: _upscaling ? l.upscaleComputing : null,
                errorMessage: sourceError,
              ),
            ),

          // ── Scrollable: settings + save options + action ──────────────
          Expanded(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(
                AppSpacing.md,
                0,
                AppSpacing.md,
                120,
              ),
              children: [
                if (!isBatch)
                  const SizedBox.shrink()
                else ...[
                  CompressEstimateCard(
                    originalBytes: _originalBytes,
                    estimate: _estimate,
                  ),
                  const SizedBox(height: AppSpacing.md),
                ],

                // ── Mode content ───────────────────────────────────────────────
                AnimatedSwitcher(
                  duration: AppDuration.normal,
                  switchInCurve: AppCurves.decelerate,
                  transitionBuilder: fadeScaleTransition,
                  child: _mode == _Mode.auto
                      ? const SizedBox.shrink(key: ValueKey('auto'))
                      : HaynAdvancedSettingsCard(
                          key: const ValueKey('advanced'),
                          format: shownFormat,
                          offered: offered,
                          autoResolved: autoResolved,
                          formatNote: _formatNote,
                          quality: _quality,
                          keepMetadata: _keepMetadata,
                          bitDepth: _isSingle ? _bitDepth : null,
                          sourceBitDepth:
                              _facts?.bitDepth ??
                              ((_info?.bitDepth ?? 0) > 0
                                  ? _info!.bitDepth
                                  : null),
                          onBitDepthChanged: (v) {
                            setState(() => _pickedBitDepth = v);
                            _scheduleEncode();
                          },
                          onFormatChanged: (v) {
                            setState(() => _pickedFormat = v);
                            _scheduleEncode();
                            _scheduleEstimate();
                          },
                          onQualityChanged: (v) {
                            setState(() => _pickedQuality = v);
                            _scheduleEncode();
                            _scheduleEstimate();
                          },
                          size: animationSize == null
                              ? _facts?.upright
                              : (
                                  width: animationSize.width.round(),
                                  height: animationSize.height.round(),
                                ),
                          scale: _scale,
                          onScaleChanged: crop != null || _isUpscale
                              ? null
                              : (v) {
                                  setState(() => _pickedScale = v);
                                  _scheduleEncode();
                                  _scheduleEstimate();
                                },
                          onKeepMetaChanged: (v) {
                            setState(() => _pickedKeepMetadata = v);
                            _scheduleEncode();
                          },
                          // A replaced original keeps its capture time.
                          keepOriginalTime: _replaceOriginal
                              ? null
                              : _keepOriginalTime,
                          onKeepOriginalTimeChanged: _replaceOriginal
                              ? null
                              : (v) =>
                                    setState(() => _pickedKeepOriginalTime = v),
                        ),
                ),

                // ── Save mode: a new copy, or in the original's place ─────────
                if (_copyOnly)
                  const SizedBox(height: AppSpacing.md)
                else
                  Padding(
                    padding: const EdgeInsets.only(top: AppSpacing.md),
                    child: HaynSegmentedPill<bool>(
                      value: _replaceOriginal,
                      onChanged: (v) {
                        if (v == _replaceOriginal) return;
                        setState(() => _replaceOriginal = v);
                        if (crop != null || !_keepOriginalTime)
                          _scheduleEncode();
                      },
                      items: crop != null
                          ? [
                              HaynSegmentItem(
                                value: true,
                                label: l.cropSaveModeOriginal,
                              ),
                              HaynSegmentItem(
                                value: false,
                                label: l.cropSaveModeCopy,
                              ),
                            ]
                          : [
                              HaynSegmentItem(
                                value: false,
                                label: l.compressSaveModeCopy,
                              ),
                              HaynSegmentItem(
                                value: true,
                                label: l.compressSaveModeReplace,
                              ),
                            ],
                    ),
                  ),
                if (_replaceOriginal) ...[
                  const SizedBox(height: AppSpacing.s2),
                  Text(
                    crop != null
                        ? (NativeImageEncoder.android
                              ? l.cropReplaceOriginalAndroidHint
                              : l.cropReplaceOriginalIosHint)
                        : (NativeImageEncoder.android
                              ? l.compressReplaceAndroidHint
                              : l.compressReplaceIosHint),
                    style: theme.textTheme.bodySmall?.copyWith(color: hc.text2),
                    textAlign: TextAlign.center,
                  ),
                ],
                const SizedBox(height: AppSpacing.lg),

                // ── Primary action button ────────────────────────────────────
                HaynPrimaryButton(
                  label: actionLabel,
                  icon: (crop != null || _isUpscale)
                      ? Icons.check_rounded
                      : Icons.compress_rounded,
                  onPressed: canSave ? _apply : null,
                  size: HaynButtonSize.large,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// _AssetSwitcherTile — small thumbnail used to switch the comparison preview
// to a specific asset in a batch.
// ─────────────────────────────────────────────────────────────────────────────

class _AssetSwitcherTile extends StatelessWidget {
  const _AssetSwitcherTile({
    required this.id,
    required this.selected,
    required this.onTap,
  });

  final String id;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final hc = context.hc;
    return GestureDetector(
      onTap: onTap,
      child: AnimatedContainer(
        duration: AppDuration.fast,
        width: 56,
        height: 56,
        decoration: BoxDecoration(
          color: hc.surfaceSunken,
          borderRadius: BorderRadius.circular(AppRadius.md),
          border: Border.all(
            color: selected ? hc.accent : Colors.transparent,
            width: 2.5,
          ),
        ),
        clipBehavior: Clip.antiAlias,
        child: IdThumbnail(id: id, placeholderColor: hc.surfaceSunken),
      ),
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// CompressResultCard — the TRUTH for a single image: actual original → actual
// encoded bytes + percent, plus the format actually produced (which may differ
// from the request if a fallback kicked in). No heuristic. Shows a warning tone
// if the chosen format grew the file (e.g. PNG of a photo or 2x upscale).
// ─────────────────────────────────────────────────────────────────────────────

@visibleForTesting
class CompressResultCard extends StatelessWidget {
  const CompressResultCard({
    required this.encoding,
    required this.failed,
    required this.beforeBytes,
    required this.encoded,
    this.loadingLabel,
    this.errorMessage,
  });

  final bool encoding;
  final bool failed;
  final int beforeBytes;
  final EncodedImage? encoded;
  final String? loadingLabel;
  final String? errorMessage;

  @override
  Widget build(BuildContext context) {
    final hc = context.hc;
    final theme = Theme.of(context);
    final l = AppLocalizations.of(context);

    final loading =
        !failed && (encoding || encoded == null || beforeBytes == 0);
    final after = encoded?.bytes.length ?? 0;
    final grew = after > beforeBytes && beforeBytes > 0;
    final pct = beforeBytes == 0
        ? 0
        : (((beforeBytes - after).abs() / beforeBytes) * 100).round();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.md,
            vertical: AppSpacing.s3,
          ),
          decoration: BoxDecoration(
            color: (failed || grew) ? hc.surfaceSunken : hc.successSoft,
            borderRadius: BorderRadius.circular(AppRadius.lg),
          ),
          child: failed
              ? Row(
                  children: [
                    Icon(
                      Icons.error_outline_rounded,
                      size: 18,
                      color: hc.text3,
                    ),
                    const SizedBox(width: AppSpacing.s3),
                    Flexible(
                      child: Text(
                        errorMessage ?? l.compressPreviewFailed,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: hc.text2,
                        ),
                      ),
                    ),
                  ],
                )
              : loading
              ? Row(
                  children: [
                    SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: hc.text3,
                      ),
                    ),
                    const SizedBox(width: AppSpacing.s3),
                    Text(
                      loadingLabel ?? l.compressComputing,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: hc.text2,
                      ),
                    ),
                  ],
                )
              // Sizes at the start, format and change at the end; when large
              // text leaves no room the chips go to a line of their own
              // instead of squeezing the sizes away (UI-51).
              : Wrap(
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: AppSpacing.s2,
                  runSpacing: AppSpacing.s2,
                  children: [
                    Wrap(
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: AppSpacing.s2,
                      children: [
                        Text(
                          formatFileSize(beforeBytes),
                          style: theme.textTheme.titleMedium?.copyWith(
                            color: hc.text3,
                            decoration: TextDecoration.lineThrough,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                        Icon(
                          Icons.arrow_forward_rounded,
                          size: 16,
                          color: hc.text3,
                        ),
                        Text(
                          formatFileSize(after),
                          style: theme.textTheme.titleMedium?.copyWith(
                            color: grew ? hc.warningColor : hc.successColor,
                            fontWeight: FontWeight.w800,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ],
                    ),
                    Wrap(
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: AppSpacing.s2,
                      runSpacing: AppSpacing.s2,
                      children: [
                        // Actual format produced (surfaces any fallback).
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: AppSpacing.s2,
                            vertical: 3,
                          ),
                          decoration: BoxDecoration(
                            color: hc.surface2,
                            borderRadius: BorderRadius.circular(AppRadius.sm),
                          ),
                          child: Text(
                            encoded!.format.techName,
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: hc.text2,
                            ),
                          ),
                        ),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: AppSpacing.s2,
                            vertical: 3,
                          ),
                          decoration: BoxDecoration(
                            color: grew ? hc.warningColor : hc.successColor,
                            borderRadius: BorderRadius.circular(AppRadius.full),
                          ),
                          child: Text(
                            grew ? '\u2066+$pct%\u2069' : '\u2066−$pct%\u2069',
                            style: theme.textTheme.labelMedium?.copyWith(
                              color: Colors.white,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
        ),
      ],
    );
  }
}
